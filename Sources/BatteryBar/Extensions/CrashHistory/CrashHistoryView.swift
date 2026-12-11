import AppKit
final class CrashHistoryView: ToolPage {
    private let controller: () -> CrashHistoryController?
    private weak var observed: CrashHistoryController?
    private var attached = false
    private let scanButton = ToolActionButton("Scan Reports", id: "crashHistory.scan")
    private let cancelButton = ToolActionButton("Cancel Scan", id: "crashHistory.cancel")
    init(controller: @escaping () -> CrashHistoryController?, back: @escaping () -> Void) {
        self.controller = controller
        super.init(id: "crashHistory", title: "Crash & Restart History", subtitle: "A short summary of the diagnostic reports your Mac makes available.", back: back)
        note.stringValue = "Read only when you choose Scan Reports. App name, report time and count only. No raw reports are saved or uploaded. Current reports only; Retired reports are not included."
        scanButton.actionBlock = { [weak self] in self?.controller()?.scan() }
        cancelButton.actionBlock = { [weak self] in self?.controller()?.cancel() }
        for button in [scanButton, cancelButton] { actions.addArrangedSubview(button) }; render()
    }
    required init?(coder: NSCoder) { nil }
    func start() { attached = true; ownersChanged() }
    func stop() { attached = false; observed?.onChange = {}; observed?.detach(); observed = nil; render() }
    func ownersChanged() {
        guard attached else { return }; let next = controller()
        if observed !== next { observed?.onChange = {}; observed?.detach(); observed = next }
        observed?.onChange = { [weak self] in self?.render() }; observed?.attach(); render()
    }
    private func render() {
        clearBody(); let owner = controller()
        scanButton.isEnabled = attached && owner?.scanning == false
        cancelButton.isEnabled = attached && owner?.scanning == true
        if let result = owner?.result {
            if result.readableLocations > 0 {
                let apps = result.reports.filter { $0.kind == .app }.count, restarts = result.reports.filter { $0.kind == .restart }.count
                let incomplete = result.unavailableLocations > 0 || result.limited || result.skipped > 0
                let appCount = incomplete && apps == 0 ? "—" : String(apps)
                let restartCount = incomplete && restarts == 0 ? "—" : String(restarts)
                addBody(Self.label("App crash reports: \(appCount)     Restart reports: \(restartCount)     Last 30 days", size: 16, bold: true))
                addBody(Self.label("Counts include only the reports available in this scan.", size: 12))
                let formatter = DateFormatter(); formatter.dateStyle = .medium; formatter.timeStyle = .short
                var ordered: [String] = [], groups: [String: [CrashReport]] = [:]
                for report in result.reports {
                    let key = report.kind.rawValue + "|" + report.name
                    if groups[key] == nil { ordered.append(key) }; groups[key, default: []].append(report)
                }
                for key in ordered {
                    guard let group = groups[key], let latest = group.max(by: { $0.date < $1.date }) else { continue }
                    addBody(Self.label(latest.name, size: 17, bold: true))
                    addBody(Self.label("\(latest.kind.rawValue) · \(formatter.string(from: latest.date)) · \(group.count) \(group.count == 1 ? "report" : "reports")", size: 13))
                }
                if result.reports.isEmpty { addBody(Self.label("No reports available in this scan.")) }
            } else { addBody(Self.label("App crash reports: —     Restart reports: —", size: 17, bold: true)) }
            if result.unavailableLocations > 0 {
                addBody(Self.label("Some report locations are unavailable. Full Disk Access may be needed for system reports; review access in System Settings. No permission is changed automatically.", size: 13))
            }
        } else { addBody(Self.label("Choose Scan Reports to read available records from the last 30 days.")) }
        status.stringValue = owner?.message ?? "Crash history is unavailable."
        linkKeys(); needsLayout = true
    }
}

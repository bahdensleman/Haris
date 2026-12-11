import AppKit
final class OpenPortsView: ToolPage {
    private let controller: () -> OpenPortsController?
    private weak var observed: OpenPortsController?
    private var attached = false
    private let refreshButton = ToolActionButton("Refresh Ports", id: "openPorts.refresh")
    private let cancelButton = ToolActionButton("Cancel", id: "openPorts.cancel")
    init(controller: @escaping () -> OpenPortsController?, back: @escaping () -> Void) {
        self.controller = controller
        super.init(id: "openPorts", title: "Open Ports", subtitle: "See which of your own processes have TCP listeners or bound UDP ports.", back: back)
        note.stringValue = "A local snapshot, refreshed on click. No network probe or remote-address lookup. Open does not mean unsafe. UDP binding does not prove reachability."
        refreshButton.actionBlock = { [weak self] in self?.controller()?.refresh() }
        cancelButton.actionBlock = { [weak self] in self?.controller()?.cancel() }
        for button in [refreshButton, cancelButton] { actions.addArrangedSubview(button) }; render()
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
        refreshButton.isEnabled = attached && owner?.scanning == false && owner?.isIdle == true
        cancelButton.isEnabled = attached && owner?.scanning == true
        if let result = owner?.result {
            if let checked = owner?.checkedAt {
                let date = DateFormatter(); date.dateStyle = .short; date.timeStyle = .medium
                addBody(Self.label("Snapshot · \(date.string(from: checked))", size: 13))
            }
            for row in result.records {
                addBody(Self.label(row.name, size: 17, bold: true))
                let detail = Self.label("\(row.port) · \(row.transport)     \(row.scope)")
                if row.quitIdentity != nil {
                    let quit = ToolActionButton("Quit App…", id: "openPorts.quit." + row.id) { [weak self] in
                        self?.controller()?.reviewQuit(row); self?.focusConfirmation()
                    }
                    quit.setAccessibilityLabel("Ask \(row.name) to quit"); quit.isEnabled = owner?.canQuit(row) == true
                    let line = NSStackView(views: [detail, quit]); line.spacing = 20; addBody(line)
                } else { addBody(detail); addBody(Self.label("Quit this process in its own app or terminal.", size: 12)) }
            }
            if result.records.isEmpty { addBody(Self.label(result.unavailable ? "Ports unavailable — no complete snapshot." : "No matching rows in this snapshot.")) }
            if let pending = owner?.confirmation {
                addBody(Self.label("Ask \(pending.apps.map(\.name).joined(separator: ", ")) to quit?", size: 17, bold: true))
                addBody(Self.label("The app can ask you to save or refuse. Nothing is forced."))
                let cancel = ToolActionButton("Cancel", id: "openPorts.cancelQuit") { [weak self] in self?.controller()?.cancelQuit() }
                let confirm = ToolActionButton("Send Quit Request", id: "openPorts.confirm") { [weak self] in self?.controller()?.confirmQuit(pending.id) }
                addBody(NSStackView(views: [cancel, confirm]))
            }
        } else { addBody(Self.label("Choose Refresh Ports. Nothing is scanned automatically.")) }
        status.stringValue = owner?.message ?? "Open Ports is unavailable."
        linkKeys(); needsLayout = true
    }
    private func focusConfirmation() {
        if let cancel = body.subviews.flatMap(\.subviews).first(where: { $0.accessibilityIdentifier() == "openPorts.cancelQuit" }) {
            cancel.scrollToVisible(cancel.bounds); window?.makeFirstResponder(cancel)
        }
    }
}

import AppKit
final class QuitAppsView: ToolPage {
    let footer = ToolFlippedStack()
    let confirmationCard = ToolFlippedStack()
    var sectionOrder: [String] { sections.map(\.0) }
    private var sections: [(String, NSView)] { [("notice",note),("list",scroll),("footer",footer),("actions",actions),("confirmation",confirmationCard)] }
    private let controller: () -> QuitAppsController?
    private weak var observed: QuitAppsController?
    private var attached = false
    private let reviewButton = ToolActionButton("Review Selected…", id: "quitApps.review")
    private let refreshButton = ToolActionButton("Refresh", id: "quitApps.refresh")
    init(controller: @escaping () -> QuitAppsController?, back: @escaping () -> Void) {
        self.controller = controller
        super.init(id: "quitApps", title: "Quit Apps Safely", subtitle: "Choose apps to close normally. Keep the ones you need open.", back: back)
        note.stringValue = "Your apps can ask you to save\nHaris sends a normal quit request. Nothing is forced, and no memory-saving estimate is shown."
        let notice = NSMutableAttributedString(string: note.stringValue, attributes: [.font:NSFont.systemFont(ofSize:14)])
        notice.addAttribute(.font,value:NSFont.systemFont(ofSize:14,weight:.semibold),range:NSRange(location:0,length:"Your apps can ask you to save".utf16.count))
        note.attributedStringValue = notice
        for stack in [footer,confirmationCard] { stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 8; addSubview(stack) }
        confirmationCard.edgeInsets = NSEdgeInsets(top:12,left:16,bottom:12,right:16)
        confirmationCard.wantsLayer = true; confirmationCard.layer?.cornerRadius = 12
        note.drawsBackground = true; note.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.08)
        note.wantsLayer = true; note.layer?.cornerRadius = 10
        reviewButton.actionBlock = { [weak self] in self?.controller()?.review(); self?.focusConfirmation() }
        refreshButton.actionBlock = { [weak self] in self?.controller()?.refresh() }
        actions.addArrangedSubview(refreshButton); actions.addArrangedSubview(reviewButton); render()
    }
    required init?(coder: NSCoder) { nil }
    func start() { attached = true; ownersChanged() }
    func stop() { attached = false; observed?.onChange = {}; observed?.detach(); observed = nil; render() }
    func ownersChanged() {
        guard attached else { return }; let next = controller()
        if observed !== next { observed?.onChange = {}; observed?.detach(); observed = next }
        observed?.onChange = { [weak self] in self?.render() }; observed?.attach(); render()
    }
    private func focusConfirmation() {
        let button = confirmationCard.subviews.flatMap(\.subviews).first { $0.accessibilityIdentifier() == "quitApps.cancel" }
        if let button { button.scrollToVisible(button.bounds); window?.makeFirstResponder(button) }
    }
    private func addConfirmation(_ view: NSView) {
        confirmationCard.addArrangedSubview(view)
        view.widthAnchor.constraint(equalTo:confirmationCard.widthAnchor,constant:-32).isActive = true
    }
    override func layout() {
        super.layout()
        let width=max(1,bounds.width-64), cardHeight:CGFloat=confirmationCard.isHidden ? 0 : 164
        let listHeight=max(40,bounds.height-436-cardHeight)
        scroll.frame=NSRect(x:32,y:240,width:width,height:listHeight)
        footer.frame=NSRect(x:32,y:scroll.frame.maxY+8,width:width,height:48)
        actions.frame=NSRect(x:32,y:footer.frame.maxY+8,width:width,height:38)
        confirmationCard.frame=NSRect(x:32,y:actions.frame.maxY+12,width:width,height:cardHeight)
        confirmationCard.layer?.backgroundColor=NSColor.controlBackgroundColor.cgColor
        status.frame=NSRect(x:32,y:confirmationCard.frame.maxY+8,width:width,height:54)
    }
    override func linkKeys() {
        func buttons(_ view:NSView)->[NSButton] { (view as? NSButton).map{[$0]} ?? view.subviews.flatMap(buttons) }
        let controls:[NSView]=[backButton]+sections.flatMap{buttons($0.1)}.filter{$0.isEnabled && !$0.isHiddenOrHasHiddenAncestor}
        for (index,control) in controls.enumerated() { control.nextKeyView=index+1<controls.count ? controls[index+1] : exitKeyView }
    }
    private func render() {
        let focused = (window?.firstResponder as? NSView)?.accessibilityIdentifier()
        clearBody()
        for stack in [footer,confirmationCard] { for child in stack.arrangedSubviews { stack.removeArrangedSubview(child); child.removeFromSuperview() } }
        let owner = controller()
        footer.addArrangedSubview(Self.label(owner?.keepOpenSummary ?? "Keep open · 0 apps", size: 14, bold: true))
        let headings = NSStackView(views: [Self.label("APP", size: 12, bold: true), Self.label("SELECT TO QUIT", size: 12, bold: true), Self.label("KEEP OPEN", size: 12, bold: true)])
        headings.spacing = 14; addBody(headings)
        for (index, field) in headings.arrangedSubviews.enumerated() {
            field.widthAnchor.constraint(equalTo:headings.widthAnchor,multiplier:[0.55,0.25,0.20][index],constant:[-14,-7,-7][index]).isActive = true
        }
        for app in owner?.apps ?? [] {
            let label = Self.label(owner?.displayName(app) ?? app.name, size: 16, bold: true)
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            let selected = ToolActionButton("Select to quit", id: "quitApps.select.\(app.identity.pid)")
            selected.title = owner?.selected.contains(app.identity) == true ? "Selected" : "Not selected"
            selected.setButtonType(.switch); selected.state = owner?.selected.contains(app.identity) == true ? .on : .off
            selected.isEnabled = attached && owner?.available == true && owner?.isEligible(app) == true
            selected.setAccessibilityLabel("Select \(app.name) to quit")
            selected.actionBlock = { [weak self, weak selected] in self?.controller()?.select(app.identity, selected?.state == .on) }
            let keep = ToolActionButton("Keep open", id: "quitApps.keep.\(app.identity.pid)")
            keep.title = owner?.exclusions.contains(app.identity.bundleID) == true ? "Always keep open" : "Keep open"
            keep.setButtonType(.switch); keep.state = owner?.exclusions.contains(app.identity.bundleID) == true ? .on : .off
            keep.isEnabled = attached && owner?.available == true
            keep.setAccessibilityLabel("Always keep \(app.name) open")
            keep.actionBlock = { [weak self, weak keep] in self?.controller()?.keepOpen(app.identity, keep?.state == .on) }
            let row = NSStackView(views: [label, selected, keep]); row.spacing = 14
            addBody(row)
            for (index, field) in [label, selected, keep].enumerated() {
                field.widthAnchor.constraint(equalTo:row.widthAnchor,multiplier:[0.55,0.25,0.20][index],constant:[-14,-7,-7][index]).isActive = true
            }
            if let result = owner?.results[app.identity] { addBody(Self.label("\(app.name): \(result.rawValue)", size: 12)) }
        }
        for app in owner?.lastTargets ?? [] where owner?.apps.contains(where: { $0.identity == app.identity }) != true {
            if let result = owner?.results[app.identity] { addBody(Self.label("\(app.name): \(result.rawValue)", size: 13)) }
        }
        if owner?.apps.isEmpty != false { addBody(Self.label("No eligible running apps to show.")) }
        footer.addArrangedSubview(Self.label("Haris, Finder and background services are protected. Nothing starts selected.", size: 13))
        if let pending = owner?.confirmation {
            addConfirmation(Self.label("Confirmation before sending", size: 16, bold: true))
            addConfirmation(Self.label((pending.apps.count == 1 ? "Ask \(pending.apps[0].name) to quit?" : "Ask these apps to quit?") + "\n" + pending.labels.joined(separator: ", "), size: 16, bold: true))
            addConfirmation(Self.label("Apps can ask you to save or refuse. Sent requests cannot be undone."))
            let cancel = ToolActionButton("Cancel", id: "quitApps.cancel") { [weak self] in self?.controller()?.cancelConfirmation(); self?.window?.makeFirstResponder(self?.reviewButton) }
            let confirm = ToolActionButton(pending.apps.count == 1 ? "Send Quit Request" : "Send Quit Requests", id: "quitApps.confirm") { [weak self] in self?.controller()?.confirm(pending.id) }
            addConfirmation(NSStackView(views: [cancel, confirm]))
        }
        confirmationCard.isHidden = owner?.confirmation == nil
        status.stringValue = owner?.message ?? "Quit Apps Safely is unavailable."
        refreshButton.isEnabled = attached && owner != nil
        reviewButton.isEnabled = attached && owner?.available == true && owner?.selected.isEmpty == false && owner?.confirmation == nil
        linkKeys(); needsLayout = true
        func all(_ v: NSView) -> [NSView] { [v] + v.subviews.flatMap(all) }
        if let focused, let next = all(self).first(where: { $0.accessibilityIdentifier() == focused }) { window?.makeFirstResponder(next) }
    }
}

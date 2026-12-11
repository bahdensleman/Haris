import AppKit
import BatteryBarCore

final class ConnectionHistoryView: NSView {
    private let controller: () -> ConnectionHistoryController?
    private let backButton = ActionButton("Extensions",id:"connectionHistory.back")
    private let toggle = NSSwitch()
    private let clearButton = ActionButton("Clear History…",id:"connectionHistory.clear")
    private let status = NSTextField(wrappingLabelWithString:"")
    private let summary = NSTextField(wrappingLabelWithString:"")
    private let timeline = NSTextView()
    private var attached = false, generation = UUID()
    private weak var observed: ConnectionHistoryController?
    var firstControl: NSView? { backButton }
    weak var exitKeyView: NSView? { didSet { linkKeys() } }
    init(controller: @escaping () -> ConnectionHistoryController?, back: @escaping () -> Void) {
        self.controller=controller;super.init(frame:NSRect(x:0,y:0,width:856,height:640))
        setAccessibilityIdentifier("connectionHistory.root");backButton.performAction=back
        clearButton.performAction={ [weak self] in self?.confirmClear() }
        toggle.target=self;toggle.action=#selector(toggled);toggle.setAccessibilityIdentifier("connectionHistory.toggle");toggle.setAccessibilityLabel("Record connection history")
        let title=NSTextField(labelWithString:"Connection History");title.font = .systemFont(ofSize:28,weight:.bold)
        let heading=NSStackView(views:[title]);heading.spacing=12
        let notice=label("Records local connection changes while Haris is running.\nThis does not check access to Internet sites.\nSleep, closed-app and disabled periods appear as Not observed.",14)
        let scroll=NSScrollView();scroll.hasVerticalScroller=true;scroll.drawsBackground=false
        timeline.isEditable=false;timeline.isSelectable=true;timeline.drawsBackground=false;timeline.textColor = .labelColor
        timeline.font = .systemFont(ofSize:13);timeline.isVerticallyResizable=true;timeline.isHorizontallyResizable=false
        timeline.autoresizingMask=[.width];timeline.textContainer?.widthTracksTextView=true
        timeline.setAccessibilityIdentifier("connectionHistory.timeline");scroll.documentView=timeline
        let controls=NSStackView(views:[NSView(),clearButton]);controls.spacing=12
        let toggleTitle=NSTextField(labelWithString:"Record connection history");toggleTitle.font = .systemFont(ofSize:15,weight:.semibold)
        toggleTitle.setContentCompressionResistancePriority(.required,for:.horizontal)
        let toggleRow=NSStackView(views:[toggleTitle,NSView(),toggle]);toggleRow.spacing=12
        let historyCard=card([status,summary,scroll])
        let content=NSStackView(views:[backButton,heading,label("See when your Mac had no usable local network path.",15),
            card([notice],info:true),card([toggleRow,label("Off by default · stored locally · up to 30 days, subject to the history limit.",12)]),historyCard,controls])
        content.orientation = .vertical;content.alignment = .leading;content.spacing=12
        content.translatesAutoresizingMaskIntoConstraints=false;addSubview(content)
        NSLayoutConstraint.activate([content.leadingAnchor.constraint(equalTo:leadingAnchor,constant:32),content.trailingAnchor.constraint(equalTo:trailingAnchor,constant:-32),
            content.topAnchor.constraint(equalTo:topAnchor,constant:28),content.bottomAnchor.constraint(equalTo:bottomAnchor,constant:-24),scroll.heightAnchor.constraint(greaterThanOrEqualToConstant:60)])
        for view in content.arrangedSubviews where view !== backButton && view !== heading && view !== toggle {view.widthAnchor.constraint(equalTo:content.widthAnchor).isActive=true}
        status.textColor = .secondaryLabelColor;summary.font = .systemFont(ofSize:13);render()
    }
    required init?(coder:NSCoder){nil}
    override var isFlipped:Bool{true}
    override func draw(_ dirtyRect:NSRect){OverviewPalette.pane(OverviewPalette.isDark(self)).setFill();bounds.fill()}
    func start(){attached=true;ownersChanged()}
    func stop(){attached=false;generation=UUID();observed?.onChange={};observed=nil}
    func ownersChanged(){if attached {observed?.onChange={};observed=controller();observed?.onChange={ [weak self] in self?.render() }};render()}
    @objc private func toggled(){controller()?.setEnabled(toggle.state == .on)}
    private func render(){
        let owner=controller()
        toggle.state=owner?.enabled == true ? .on:.off;toggle.isEnabled=owner != nil && owner?.loading == false
        clearButton.isEnabled=owner != nil && owner?.loading == false && (owner?.available == false || owner?.history.records.isEmpty == false)
        status.stringValue=owner?.message ?? "Unavailable"
        if let owner {
            let rows=owner.visibleRecords
            summary.isHidden=rows.isEmpty
            summary.stringValue="Observed connection-loss starts: \(owner.interruptionCount). Observed disconnected time: \(owner.observedInterruptionSeconds.formatted(.number.precision(.fractionLength(0)))) seconds."
            if owner.history.truncated {summary.stringValue += " Older records were removed by the retention limit."}
            timeline.string=rows.reversed().map(Self.describe).joined(separator:"\n\n")
            if rows.isEmpty {timeline.string="No recorded events. Turn on recording to begin a local connection timeline."}
        }
        linkKeys()
    }
    static func describe(_ row:ConnectionRecord)->String{
        let state:String
        switch row.state {
        case .available:state="Local network path available"
        case .unavailable:state=row.startKnown ? "Local connection lost":"Already disconnected when observation began"
        case .connectionNeeded:state="Connection needed — Internet access not tested"
        case .unknown:state="Not observed"
        }
        var text=row.startWall.formatted(date:.abbreviated,time:.standard)+" — "+state
        if let duration=row.observedDurationSeconds {text += " · \(duration.formatted(.number.precision(.fractionLength(0)))) observed seconds"}
        else if row.endReason != nil {text += " · duration unknown"}
        if row.endReason == .clockChanged {text += " · clock changed"}
        if row.endReason == .unknown {text += " · observation ended unexpectedly"}
        if row.endReason == .sleep {text += " · Mac asleep"}
        if row.endReason == .stopped {text += " · recording stopped cleanly"}
        if row.endReason == .recordingOff {text += " · recording turned off"}
        if row.endReason == .paused {text += " · recording paused"}
        return text
    }
    private func confirmClear(){
        guard attached,let window,controller()?.loading == false else{return};let token=generation
        let alert=NSAlert();alert.messageText="Clear connection history?";alert.informativeText="This removes the locally saved timeline. Recording starts a new baseline if it is still enabled."
        alert.addButton(withTitle:"Cancel");alert.addButton(withTitle:"Clear History");alert.buttons.first?.keyEquivalent="\r"
        alert.beginSheetModal(for:window){ [weak self] response in
            guard let self,attached,generation == token else{return}
            if response == .alertSecondButtonReturn {controller()?.clear()};window.makeFirstResponder(clearButton)
        }
    }
    private func linkKeys(){
        let candidates:[NSControl]=[backButton,toggle,clearButton]
        let controls=candidates.filter{!$0.isHidden && $0.isEnabled}
        for (index,item) in controls.enumerated(){item.nextKeyView=index+1<controls.count ? controls[index+1]:exitKeyView}
    }
    private func label(_ text:String,_ size:CGFloat)->NSTextField{let f=NSTextField(wrappingLabelWithString:text);f.font = .systemFont(ofSize:size);return f}
    private func card(_ views:[NSView],info:Bool=false)->NSView{
        let stack=NSStackView(views:views);stack.orientation = .vertical;stack.alignment = .leading;stack.spacing=12
        let view:NSView=info ? InfoBackground():ExtensionsView.CardView();stack.translatesAutoresizingMaskIntoConstraints=false;view.addSubview(stack)
        NSLayoutConstraint.activate([stack.leadingAnchor.constraint(equalTo:view.leadingAnchor,constant:12),stack.trailingAnchor.constraint(equalTo:view.trailingAnchor,constant:-12),stack.topAnchor.constraint(equalTo:view.topAnchor,constant:12),stack.bottomAnchor.constraint(equalTo:view.bottomAnchor,constant:-12)])
        for child in views{child.widthAnchor.constraint(equalTo:stack.widthAnchor).isActive=true};return view
    }
    private final class InfoBackground:NSView{
        override func draw(_ dirtyRect:NSRect){NSColor.controlAccentColor.withAlphaComponent(OverviewPalette.isDark(self) ? 0.16:0.07).setFill();NSBezierPath(roundedRect:bounds,xRadius:8,yRadius:8).fill()}
    }
    private final class ActionButton:NSButton{
        var performAction:()->Void={}
        init(_ title:String,id:String){super.init(frame:.zero);self.title=title;bezelStyle = .rounded;setAccessibilityIdentifier(id);target=self;action=#selector(clicked)}
        required init?(coder:NSCoder){nil}
        @objc private func clicked(){performAction()}
    }
}

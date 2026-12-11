import AppKit

final class ScreenToolsView: NSView {
    private let controller: () -> ScreenToolsController?
    private weak var observed: ScreenToolsController?
    private var attached = false
    private let backButton = ScreenToolButton("Extensions",id:"screenTools.back")
    private let cleanButton = ScreenToolButton("Start Cleaning",id:"screenTools.clean")
    private let pixelButton = ScreenToolButton("Start Pixel Check",id:"screenTools.pixels")
    private let displayPicker = NSPopUpButton()
    private let status = NSTextField(wrappingLabelWithString:"")
    var firstControl: NSView? { backButton }
    weak var exitKeyView: NSView? { didSet { linkKeys() } }
    init(controller: @escaping () -> ScreenToolsController?, back: @escaping () -> Void) {
        self.controller=controller;super.init(frame:NSRect(x:0,y:0,width:856,height:640))
        setAccessibilityIdentifier("screenTools.root");backButton.performAction=back
        for button in [cleanButton,pixelButton] { button.bezelColor = .controlAccentColor; button.contentTintColor = .white }
        cleanButton.performAction={ [weak self] in self?.controller()?.start(.cleaning) }
        pixelButton.performAction={ [weak self] in self?.controller()?.start(.pixels) }
        displayPicker.target=self;displayPicker.action=#selector(selectedDisplay)
        displayPicker.setAccessibilityIdentifier("screenTools.display");displayPicker.setAccessibilityLabel("Display for Screen Tools")
        let title=NSTextField(labelWithString:"Screen Tools");title.font = .systemFont(ofSize:28,weight:.bold)
        let heading=NSStackView(views:[title]);heading.spacing=14
        let displayRow=NSStackView(views:[NSTextField(labelWithString:"Display"),displayPicker]);displayRow.spacing=16
        displayPicker.widthAnchor.constraint(greaterThanOrEqualToConstant:240).isActive=true
        let cleanExample=ScreenToolsSwatch(colors:[.black]);cleanExample.heightAnchor.constraint(equalToConstant:94).isActive=true
        let pixelExample=ScreenToolsSwatch(colors:[.white,.black,.red,.green,.blue]);pixelExample.heightAnchor.constraint(equalToConstant:94).isActive=true
        let cleaning=card([label("Cleaning Screen",21,bold:true),label("A dark surface makes dust easier to see.",14),cleanExample,
            label("30 seconds · Escape or Exit to close.\nKeyboard and system shortcuts remain active. This is a dark screen, not a keyboard lock.",13),cleanButton])
        let pixels=card([label("Pixel Check",21,bold:true),label("Look for dots that stay dark or keep one color.",14),pixelExample,
            label("White, black, red, green and blue.\nChange colors yourself — no flashing. Hide controls with H to inspect the entire display.",13),pixelButton])
        let cards=NSStackView(views:[cleaning,pixels]);cards.spacing=16;cards.distribution = .fillEqually;cards.alignment = .top
        let notice=label("Escape or Exit closes the screen. Switching apps, sleep or disconnecting the display also ends it. Only the selected display is covered.",13)
        let content=NSStackView(views:[backButton,heading,label("A clear screen for cleaning and a simple visual pixel check.",15),displayRow,cards,notice,status])
        content.orientation = .vertical;content.alignment = .leading;content.spacing=18;content.translatesAutoresizingMaskIntoConstraints=false;addSubview(content)
        NSLayoutConstraint.activate([content.leadingAnchor.constraint(equalTo:leadingAnchor,constant:32),content.trailingAnchor.constraint(equalTo:trailingAnchor,constant:-32),content.topAnchor.constraint(equalTo:topAnchor,constant:28),content.bottomAnchor.constraint(lessThanOrEqualTo:bottomAnchor,constant:-24)])
        for view in content.arrangedSubviews where view !== backButton && view !== heading { view.widthAnchor.constraint(equalTo:content.widthAnchor).isActive=true }
        status.textColor = .secondaryLabelColor;status.font = .systemFont(ofSize:12);render()
    }
    required init?(coder:NSCoder){nil}
    override var isFlipped:Bool{true}
    override func draw(_ dirtyRect:NSRect){OverviewPalette.pane(OverviewPalette.isDark(self)).setFill();bounds.fill()}
    func start(){attached=true;ownersChanged()}
    // Leaving the page only pauses rendering; a running overlay session ends through its own exits or app quit.
    func stop(){attached=false;observed?.onChange={};observed=nil;render()}
    func ownersChanged(){
        guard attached else{return}
        let next=controller()
        if observed !== next {observed?.onChange={};observed=next}
        observed?.onChange={ [weak self] in self?.render() };observed?.attach();render()
    }
    @objc private func selectedDisplay(){
        guard let owner=controller() else{return};let index=displayPicker.indexOfSelectedItem-1
        owner.select(owner.displays.indices.contains(index) ? owner.displays[index].id:nil)
    }
    private func render(){
        let owner=controller();displayPicker.removeAllItems();displayPicker.addItem(withTitle:"Choose a display")
        for (index,screen) in (owner?.displays ?? []).enumerated(){
            displayPicker.addItem(withTitle:"Display \(index+1) · \(Int(screen.frame.width)) × \(Int(screen.frame.height)) pt")
            if screen.id == owner?.selectedID {displayPicker.selectItem(at:index+1)}
        }
        displayPicker.isEnabled=attached && owner?.session == nil
        cleanButton.isEnabled=attached && owner?.canStart == true;pixelButton.isEnabled=cleanButton.isEnabled
        status.stringValue=owner?.message ?? "Screen Tools is unavailable.";linkKeys()
    }
    private func linkKeys(){
        let controls:[NSControl]=[backButton,displayPicker,cleanButton,pixelButton].filter{$0.isEnabled}
        for (index,item) in controls.enumerated(){item.nextKeyView=index+1<controls.count ? controls[index+1]:exitKeyView}
    }
    private func label(_ text:String,_ size:CGFloat,bold:Bool=false)->NSTextField{let f=NSTextField(wrappingLabelWithString:text);f.font = .systemFont(ofSize:size,weight:bold ? .semibold:.regular);return f}
    private func card(_ views:[NSView])->NSView{
        let card=ExtensionsView.CardView(),stack=NSStackView(views:views);stack.orientation = .vertical;stack.alignment = .leading;stack.spacing=14
        stack.translatesAutoresizingMaskIntoConstraints=false;card.addSubview(stack)
        NSLayoutConstraint.activate([stack.leadingAnchor.constraint(equalTo:card.leadingAnchor,constant:16),stack.trailingAnchor.constraint(equalTo:card.trailingAnchor,constant:-16),stack.topAnchor.constraint(equalTo:card.topAnchor,constant:18),stack.bottomAnchor.constraint(equalTo:card.bottomAnchor,constant:-18)])
        for view in views where !(view is NSButton){view.widthAnchor.constraint(equalTo:stack.widthAnchor).isActive=true};return card
    }
}

final class ScreenToolsOverlayView: NSView {
    private var session: ScreenToolSession
    private let actions: ScreenToolActions
    private let panel = NSView()
    private let heading = NSTextField(labelWithString:"")
    private let instructions = NSTextField(wrappingLabelWithString:"")
    private let exitButton = ScreenToolButton("Exit (Esc)",id:"screenTools.overlay.exit")
    private let nextButton = ScreenToolButton("Next →",id:"screenTools.overlay.next")
    private let previousButton = ScreenToolButton("← Previous",id:"screenTools.overlay.previous")
    private let hideButton = ScreenToolButton("Hide controls (H)",id:"screenTools.overlay.hide")
    private let afterDelay: (Double, @escaping () -> Void) -> Void
    private var hideGeneration = UUID()
    var controlsHidden: Bool { panel.isHidden }
    init(session:ScreenToolSession,actions:ScreenToolActions, afterDelay: @escaping (Double, @escaping () -> Void) -> Void = { delay, action in DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: action) }){
        self.afterDelay = afterDelay
        self.session=session;self.actions=actions;super.init(frame:CGRect(origin:.zero,size:session.display.frame.size))
        setAccessibilityIdentifier("screenTools.overlay");setAccessibilityElement(true);setAccessibilityRole(.group)
        exitButton.performAction=actions.exit;nextButton.performAction=actions.next;previousButton.performAction=actions.previous
        hideButton.performAction={ [weak self] in self?.toggleControls() }
        panel.wantsLayer=true;panel.layer?.backgroundColor=NSColor(calibratedWhite:0.08,alpha:1).cgColor;panel.layer?.cornerRadius=12
        panel.setAccessibilityIdentifier("screenTools.overlay.controls")
        heading.font = .systemFont(ofSize:17,weight:.semibold);heading.textColor = .white;instructions.textColor = .white;instructions.font = .systemFont(ofSize:13)
        let buttons=NSStackView(views:[previousButton,nextButton,hideButton,exitButton]);buttons.spacing=12
        let stack=NSStackView(views:[heading,instructions,buttons]);stack.orientation = .vertical;stack.alignment = .leading;stack.spacing=12
        panel.translatesAutoresizingMaskIntoConstraints=false;stack.translatesAutoresizingMaskIntoConstraints=false;addSubview(panel);panel.addSubview(stack)
        NSLayoutConstraint.activate([panel.centerXAnchor.constraint(equalTo:centerXAnchor),panel.topAnchor.constraint(equalTo:topAnchor,constant:20),panel.widthAnchor.constraint(lessThanOrEqualTo:widthAnchor,constant:-32),stack.leadingAnchor.constraint(equalTo:panel.leadingAnchor,constant:16),stack.trailingAnchor.constraint(equalTo:panel.trailingAnchor,constant:-16),stack.topAnchor.constraint(equalTo:panel.topAnchor,constant:14),stack.bottomAnchor.constraint(equalTo:panel.bottomAnchor,constant:-14),instructions.widthAnchor.constraint(equalTo:stack.widthAnchor)])
        update(session)
    }
    required init?(coder:NSCoder){nil}
    override var isFlipped:Bool{true}
    override var acceptsFirstResponder:Bool{true}
    func update(_ session:ScreenToolSession){
        self.session=session
        let cleaning=session.mode == .cleaning
        let color=String(describing:session.color).capitalized
        heading.stringValue=cleaning ? "Cleaning · \(session.secondsRemaining ?? 0) \(session.secondsRemaining == 1 ? "second" : "seconds")":"Pixel Check · \(color)"
        instructions.stringValue=cleaning ? "Escape or Exit closes the screen. Keyboard shortcuts remain active.":"Arrows or Space change color. H hides/shows controls. Escape exits."
        previousButton.isHidden=cleaning;nextButton.isHidden=cleaning;hideButton.isHidden=cleaning
        let controls=cleaning ? [exitButton]:[previousButton,nextButton,hideButton,exitButton]
        for (index,button) in controls.enumerated(){button.nextKeyView=controls[(index+1)%controls.count]}
        setAccessibilityLabel(heading.stringValue);needsDisplay=true
    }
    private func toggleControls(){
        guard session.mode == .pixels else{return}; panel.isHidden.toggle(); window?.makeFirstResponder(self)
        hideGeneration = UUID(); let token = hideGeneration
        if panel.isHidden { afterDelay(10) { [weak self] in
            guard let self, hideGeneration == token else { return }; panel.isHidden = false
        } }
    }
    @discardableResult func handleKey(_ keyCode:UInt16,modifiers:NSEvent.ModifierFlags = []) -> Bool {
        guard modifiers.intersection([.command,.control,.option]).isEmpty else{return false}
        if keyCode == 53 {actions.exit();return true}
        guard session.mode == .pixels else{return false}
        switch keyCode {
        case 49,124:actions.next();return true
        case 123:actions.previous();return true
        case 4:toggleControls();return true
        default:return false
        }
    }
    override func keyDown(with event:NSEvent){if !handleKey(event.keyCode,modifiers:event.modifierFlags){super.keyDown(with:event)}}
    override func cancelOperation(_ sender:Any?){actions.exit()}
    override func draw(_ dirtyRect:NSRect){Self.color(session.color).setFill();bounds.fill()}
    static func color(_ color:ScreenToolColor)->NSColor{
        switch color {case .white:return .white;case .black:return .black;case .red:return .red;case .green:return .green;case .blue:return .blue}
    }
}

final class ScreenToolsWindow: NSWindow, NSWindowDelegate {
    let overlay: ScreenToolsOverlayView
    private let onExit: () -> Void
    init(session:ScreenToolSession,actions:ScreenToolActions){
        overlay=ScreenToolsOverlayView(session:session,actions:actions);onExit=actions.exit
        super.init(contentRect:session.display.frame,styleMask:.borderless,backing:.buffered,defer:true)
        isReleasedWhenClosed=false;isOpaque=true;hasShadow=false;animationBehavior = .none
        level = .screenSaver;collectionBehavior=[.moveToActiveSpace,.fullScreenAuxiliary];title="Screen Tools"
        contentView=overlay;delegate=self;setFrame(session.display.frame,display:false)
    }
    override var canBecomeKey:Bool{true}
    override var canBecomeMain:Bool{false}
    override func constrainFrameRect(_ frameRect:NSRect,to screen:NSScreen?)->NSRect{frameRect}
    override func performKeyEquivalent(with event:NSEvent)->Bool{
        if (event.keyCode == 53 || event.keyCode == 4 || !(firstResponder is NSControl)),overlay.handleKey(event.keyCode,modifiers:event.modifierFlags){return true}
        return super.performKeyEquivalent(with:event)
    }
    override func cancelOperation(_ sender:Any?){onExit()}
    func windowWillClose(_ notification:Notification){onExit()}
}

private final class ScreenToolButton: NSButton {
    var performAction:()->Void={}
    init(_ title:String,id:String){super.init(frame:.zero);self.title=title;bezelStyle = .rounded;setAccessibilityIdentifier(id);target=self;action=#selector(clicked)}
    required init?(coder:NSCoder){nil}
    @objc private func clicked(){performAction()}
}
private final class ScreenToolsSwatch:NSView {
    let colors:[ScreenToolColor]
    init(colors:[ScreenToolColor]){self.colors=colors;super.init(frame:.zero);setAccessibilityElement(false)}
    required init?(coder:NSCoder){nil}
    override func draw(_ dirtyRect:NSRect){
        for (index,color) in colors.enumerated(){let width=bounds.width/CGFloat(colors.count);ScreenToolsOverlayView.color(color).setFill();let path=NSBezierPath(roundedRect:NSRect(x:CGFloat(index)*width+3,y:1,width:width-6,height:bounds.height-2),xRadius:8,yRadius:8);path.fill();NSColor.separatorColor.setStroke();path.lineWidth=1;path.stroke()}
    }
}

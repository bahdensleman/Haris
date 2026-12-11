import AppKit
import PDFKit
import UniformTypeIdentifiers

final class HealthReportView: NSView {
    private let controller: () -> HealthReportController?
    private let backButton = ActionButton("Extensions", id: "healthReport.back")
    private let refreshButton = ActionButton("Refresh Preview", id: "healthReport.refresh")
    private let saveButton = ActionButton("Save PDF…", id: "healthReport.save")
    private let previousButton = ActionButton("Previous", id: "healthReport.previous")
    private let nextButton = ActionButton("Next", id: "healthReport.next")
    private let pageCount = NSTextField(labelWithString: "No preview")
    private let status = NSTextField(wrappingLabelWithString: "")
    private let pdf = HealthReportPreviewView()
    private var checks: [HealthReportSection: ActionButton] = [:]
    private weak var observed: HealthReportController?
    private var attached = false
    private var rendered: Data?
    var firstControl: NSView? { backButton }
    weak var exitKeyView: NSView? { didSet { linkKeys() } }
    init(controller: @escaping () -> HealthReportController?, back: @escaping () -> Void) {
        self.controller = controller; super.init(frame: NSRect(x:0,y:0,width:856,height:640))
        setAccessibilityIdentifier("healthReport.root")
        backButton.performAction = back
        refreshButton.performAction = { [weak self] in self?.controller()?.refresh() }
        saveButton.performAction = { [weak self] in self?.save() }
        previousButton.performAction = { [weak self] in guard let self else { return }; pdf.goToPreviousPage(nil); updatePages() }
        nextButton.performAction = { [weak self] in guard let self else { return }; pdf.goToNextPage(nil); updatePages() }
        let title = NSTextField(labelWithString: "Mac Report"); title.font = .systemFont(ofSize:28,weight:.bold)
        let heading = NSStackView(views:[title]); heading.spacing = 12
        let privacy = label("No app names, file paths or network identifiers. This preview uses readings already held by Haris; it does not run new tests.",13)
        var sectionViews: [NSView] = [label("Include in report",15)]
        for section in HealthReportSection.allCases {
            let button = ActionButton(section.title,id:"healthReport.section."+section.rawValue)
            button.setButtonType(.switch); button.setContentCompressionResistancePriority(.required,for:.horizontal)
            button.performAction = { [weak self, weak button] in self?.controller()?.select(section,included:button?.state == .on) }
            checks[section] = button; sectionViews.append(button)
        }
        sectionViews.append(label("Latest speed results are optional and keep their original test times.",12))
        let sections = NSStackView(views:sectionViews); sections.orientation = .vertical; sections.alignment = .leading; sections.spacing = 14
        for field in sectionViews.compactMap({$0 as? NSTextField}) { field.widthAnchor.constraint(equalTo:sections.widthAnchor).isActive = true }
        pdf.setAccessibilityIdentifier("healthReport.preview"); pdf.setAccessibilityLabel("Selected report PDF preview")
        let navigation = NSStackView(views:[previousButton,pageCount,nextButton]); navigation.spacing = 12
        let right = NSStackView(views:[pdf,navigation]); right.orientation = .vertical; right.alignment = .centerX; right.spacing = 8
        pdf.widthAnchor.constraint(equalTo:right.widthAnchor).isActive = true
        let middle = NSStackView(views:[sections,right]); middle.alignment = .top; middle.spacing = 24
        sections.widthAnchor.constraint(equalToConstant:238).isActive = true
        right.heightAnchor.constraint(equalTo:middle.heightAnchor).isActive = true
        let controls = NSStackView(views:[NSView(),refreshButton,saveButton]); controls.spacing = 10
        let content = NSStackView(views:[backButton,heading,privacy,middle,status,controls]); content.orientation = .vertical; content.alignment = .leading; content.spacing = 12
        content.translatesAutoresizingMaskIntoConstraints = false; addSubview(content)
        NSLayoutConstraint.activate([content.leadingAnchor.constraint(equalTo:leadingAnchor,constant:32),content.trailingAnchor.constraint(equalTo:trailingAnchor,constant:-32),
            content.topAnchor.constraint(equalTo:topAnchor,constant:28),content.bottomAnchor.constraint(equalTo:bottomAnchor,constant:-24),pdf.heightAnchor.constraint(greaterThanOrEqualToConstant:180)])
        for view in [privacy,middle,status,controls] { view.widthAnchor.constraint(equalTo:content.widthAnchor).isActive = true }
        status.font = .systemFont(ofSize:12); status.textColor = .secondaryLabelColor
        render()
    }
    required init?(coder:NSCoder){nil}
    override var isFlipped:Bool{true}
    override func draw(_ dirtyRect:NSRect){OverviewPalette.pane(OverviewPalette.isDark(self)).setFill();bounds.fill()}
    func start(){attached=true;ownersChanged();controller()?.open()}
    func stop(){attached=false;observed?.onChange={};observed?.close();observed=nil;render()}
    func ownersChanged(){
        if attached { observed?.onChange={}; observed=controller();observed?.onChange={ [weak self] in self?.render() };observed?.open() }
        render()
    }
    private func render(){
        let owner=controller()
        for (section,button) in checks {button.state=owner?.sections.contains(section) == true ? .on:.off;button.isEnabled=owner?.busy == false}
        refreshButton.isEnabled=owner?.busy == false;saveButton.isEnabled=owner?.canSave == true
        status.stringValue=owner?.message ?? "Mac Report is unavailable."
        let bytes=owner?.data
        if bytes != rendered {rendered=bytes;pdf.document=bytes.flatMap(PDFDocument.init(data:))}
        updatePages();linkKeys()
    }
    private func updatePages(){
        let count=pdf.document?.pageCount ?? 0
        if let document=pdf.document,let page=pdf.currentPage {pageCount.stringValue="Page \(document.index(for:page)+1) of \(count)"}
        else {pageCount.stringValue="No preview"}
        previousButton.isEnabled=pdf.canGoToPreviousPage;nextButton.isEnabled=pdf.canGoToNextPage;linkKeys()
    }
    private func save(){
        guard attached,let window else{return}
        controller()?.save { done in
            let panel=NSSavePanel();panel.allowedContentTypes=[.pdf];panel.nameFieldStringValue="Mac Report.pdf"
            panel.canCreateDirectories=true;panel.beginSheetModal(for:window){ [weak self] response in
                done(response == .OK ? panel.url:nil);window.makeFirstResponder(self?.saveButton)
            }
            return {panel.cancel(nil)}
        }
    }
    private func linkKeys(){
        let candidates:[NSControl]=[backButton]+HealthReportSection.allCases.compactMap{checks[$0]}+[previousButton,nextButton,refreshButton,saveButton]
        let controls=candidates.filter{!$0.isHidden && $0.isEnabled}
        for (index,item) in controls.enumerated(){item.nextKeyView=index+1<controls.count ? controls[index+1]:exitKeyView}
    }
    private func label(_ text:String,_ size:CGFloat)->NSTextField{let f=NSTextField(wrappingLabelWithString:text);f.font = .systemFont(ofSize:size);return f}
    private final class ActionButton:NSButton{
        var performAction:()->Void={}
        init(_ title:String,id:String){super.init(frame:.zero);self.title=title;bezelStyle = .rounded;setAccessibilityIdentifier(id);target=self;action=#selector(clicked)}
        required init?(coder:NSCoder){nil}
        @objc private func clicked(){performAction()}
    }
}

/// A paginated native PDFKit page drawn directly from the exact preview bytes.
/// Direct drawing also makes offscreen visual verification deterministic.
final class HealthReportPreviewView: NSView {
    var document: PDFDocument? { didSet { pageIndex = 0; changed() } }
    private(set) var pageIndex = 0
    var currentPage: PDFPage? { document?.page(at: pageIndex) }
    var canGoToPreviousPage: Bool { pageIndex > 0 }
    var canGoToNextPage: Bool { pageIndex + 1 < (document?.pageCount ?? 0) }
    func goToPreviousPage(_ sender: Any?) { if canGoToPreviousPage { pageIndex -= 1; changed() } }
    func goToNextPage(_ sender: Any?) { if canGoToNextPage { pageIndex += 1; changed() } }
    private func changed() {
        setAccessibilityElement(true); setAccessibilityRole(.image)
        setAccessibilityValue(currentPage?.string ?? "No preview")
        needsDisplay = true
    }
    override func draw(_ dirtyRect: NSRect) {
        NSColor.windowBackgroundColor.setFill(); bounds.fill()
        guard let page = currentPage, let context = NSGraphicsContext.current?.cgContext else { return }
        let box = page.bounds(for: .mediaBox)
        guard box.width > 0, box.height > 0 else { return }
        let scale = min(bounds.width / box.width, bounds.height / box.height)
        let origin = CGPoint(x: (bounds.width - box.width * scale) / 2, y: (bounds.height - box.height * scale) / 2)
        context.saveGState(); defer { context.restoreGState() }
        context.translateBy(x: origin.x, y: origin.y); context.scaleBy(x: scale, y: scale)
        context.setFillColor(NSColor.white.cgColor); context.fill(CGRect(origin: .zero, size: box.size))
        page.draw(with: .mediaBox, to: context)
    }
}

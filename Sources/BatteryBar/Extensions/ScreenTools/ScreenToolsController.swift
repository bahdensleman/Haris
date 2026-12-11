import AppKit

struct ScreenToolsDisplay: Equatable { let id: UInt32; let frame: CGRect }
enum ScreenToolMode { case cleaning, pixels }
enum ScreenToolColor: Int, CaseIterable { case white, black, red, green, blue }
struct ScreenToolSession: Equatable {
    let id: UUID
    let display: ScreenToolsDisplay
    let mode: ScreenToolMode
    var color: ScreenToolColor
    var secondsRemaining: Int?
}
struct ScreenToolActions { var exit: () -> Void; var next: () -> Void; var previous: () -> Void }
struct ScreenToolWindowHandle { var update: (ScreenToolSession) -> Void; var close: (Bool) -> Void }
enum ScreenToolEvent { case displaysChanged, inactive, sleep, quit }
struct ScreenToolsEnvironment {
    var displays: () -> [ScreenToolsDisplay]
    var preferredDisplay: () -> UInt32?
    var now: () -> Double
    var watch: (@escaping (ScreenToolEvent) -> Void) -> (() -> Void)
    var everySecond: (@escaping () -> Void) -> (() -> Void)
    var present: (ScreenToolSession, ScreenToolActions) -> ScreenToolWindowHandle?
    var watchKey: (@escaping (UInt16, NSEvent.ModifierFlags) -> Bool) -> (() -> Void) = { _ in {} }
}
/// State and native callbacks are confined to the main thread.
final class ScreenToolsController {
    private(set) var displays: [ScreenToolsDisplay] = []
    private(set) var selectedID: UInt32?
    private(set) var session: ScreenToolSession?
    private(set) var message = "Choose a display and a tool."
    var onChange: () -> Void = {}
    private var attached = false, watchGeneration = UUID()
    private var handle: ScreenToolWindowHandle?
    private var cancelWatch: (() -> Void)?, cancelTimer: (() -> Void)?, cancelKey: (() -> Void)?
    private var startedAt: Double?
    var canStart: Bool { attached && session == nil && displays.contains { $0.id == selectedID } }
    private let environment: ScreenToolsEnvironment
    init(environment: ScreenToolsEnvironment) { self.environment = environment }
    deinit { cancelWatch?(); cancelTimer?(); cancelKey?(); handle?.close(false) }
    func attach() {
        guard !attached else { return }; attached = true; watchGeneration = UUID()
        refreshDisplays(); let preferred = environment.preferredDisplay()
        if !displays.contains(where: { $0.id == selectedID }) { selectedID = displays.first { $0.id == preferred }?.id }
        let generation = watchGeneration
        let cancel = environment.watch { [weak self] event in
            guard let self, attached, watchGeneration == generation else { return }; self.handle(event)
        }
        if attached && watchGeneration == generation { cancelWatch = cancel } else { cancel() }
        onChange()
    }
    func detach() {
        attached = false; watchGeneration = UUID()
        let cancel = cancelWatch; cancelWatch = nil; cancel?()
        end(restoreFocus: false)
    }
    func select(_ id: UInt32?) {
        guard attached, session == nil else { return }
        selectedID = displays.first { $0.id == id }?.id; onChange()
    }
    private func refreshDisplays() {
        var seen = Set<UInt32>()
        displays = environment.displays().filter {
            let rect = $0.frame
            return seen.insert($0.id).inserted && [rect.origin.x, rect.origin.y, rect.width, rect.height].allSatisfy(\.isFinite) && rect.width > 0 && rect.height > 0
        }
        if let current = session, !displays.contains(current.display) { end(restoreFocus: false) }
        if !displays.contains(where: { $0.id == selectedID }) { selectedID = nil }
    }
    @discardableResult func start(_ mode: ScreenToolMode) -> Bool {
        guard attached, session == nil else { return false }
        refreshDisplays()
        guard let display = displays.first(where: { $0.id == selectedID }) else { message = "Choose an available display."; onChange(); return false }
        let now = environment.now()
        guard now.isFinite && now >= 0 else { message = "Could not start the screen timer."; onChange(); return false }
        let state = ScreenToolSession(id: UUID(), display: display, mode: mode, color: mode == .cleaning ? .black : .white,
                                      secondsRemaining: mode == .cleaning ? 30 : nil)
        session = state; startedAt = now
        let actions = ScreenToolActions(exit: { [weak self] in
            guard let self, session?.id == state.id else { return }; end()
        }, next: { [weak self] in self?.changeColor(1, token: state.id) }, previous: { [weak self] in self?.changeColor(-1, token: state.id) })
        guard let window = environment.present(state, actions) else {
            if session?.id == state.id { end(restoreFocus: false); message = "Could not open the selected display."; onChange() }
            return false
        }
        guard session?.id == state.id, attached else { window.close(false); return false }
        handle = window
        let stopKey = environment.watchKey { [weak self] code, modifiers in
            guard let self, session?.id == state.id, code == 53, modifiers.intersection([.command,.control,.option]).isEmpty else { return false }
            end(); return true
        }
        if session?.id == state.id { cancelKey = stopKey } else { stopKey() }
        if mode == .cleaning {
            let cancel = environment.everySecond { [weak self] in self?.tick(state.id) }
            if session?.id == state.id { cancelTimer = cancel } else { cancel() }
        }
        guard session?.id == state.id else { return false }
        message = mode == .cleaning ? "Cleaning screen is open. Escape exits." : "Pixel check is open. Change colors manually; Escape exits."
        onChange(); return session?.id == state.id
    }
    private func tick(_ token: UUID) {
        guard var current = session, current.id == token, current.mode == .cleaning, let startedAt else { return }
        let now = environment.now(), elapsed = now - startedAt
        guard now.isFinite, elapsed >= 0, elapsed < 30 else { end(); return }
        current.secondsRemaining = Int(ceil(30 - elapsed)); session = current; handle?.update(current); onChange()
    }
    private func changeColor(_ step: Int, token: UUID) {
        guard var current = session, current.id == token, current.mode == .pixels else { return }
        let colors = ScreenToolColor.allCases
        current.color = colors[(current.color.rawValue + step + colors.count) % colors.count]
        session = current; handle?.update(current); onChange()
    }
    func end(restoreFocus: Bool = true) {
        session = nil; startedAt = nil
        let timer = cancelTimer, window = handle; cancelTimer = nil; handle = nil
        let key = cancelKey; cancelKey = nil; key?()
        timer?(); window?.close(restoreFocus)
        message = "Choose a display and a tool."; onChange()
    }
    func handle(_ event: ScreenToolEvent) {
        switch event {
        case .displaysChanged: refreshDisplays(); onChange()
        case .inactive, .sleep: end(restoreFocus: false)
        case .quit: detach()
        }
    }
}

struct ScreenToolsPresentation {
    var validDisplay: (ScreenToolsDisplay) -> Bool
    var captureFocus: () -> (() -> Void)
    var show: (ScreenToolSession, ScreenToolActions) -> ScreenToolWindowHandle?
    func present(_ session: ScreenToolSession, _ actions: ScreenToolActions) -> ScreenToolWindowHandle? {
        let restore = captureFocus()
        guard validDisplay(session.display), let window = show(session, actions) else { return nil }
        return .init(update: window.update, close: { requested in window.close(false); if requested { restore() } })
    }
}
extension ScreenToolsController {
    static func live() -> ScreenToolsController {
        .init(environment: .init(displays: {
            NSScreen.screens.compactMap { screen in
                GlowDisplay.id(screen).map { ScreenToolsDisplay(id:$0,frame:screen.frame) }
            }
        }, preferredDisplay: { NSApp.mainWindow?.screen.flatMap(GlowDisplay.id) }, now: { ProcessInfo.processInfo.systemUptime }, watch: { receive in
            let app = NotificationCenter.default, workspace = NSWorkspace.shared.notificationCenter
            let registrations: [(NotificationCenter, Notification.Name, ScreenToolEvent)] = [
                (app, NSApplication.didChangeScreenParametersNotification, .displaysChanged),
                (app, NSApplication.didResignActiveNotification, .inactive),
                (app, NSApplication.willTerminateNotification, .quit),
                (workspace, NSWorkspace.willSleepNotification, .sleep),
                (workspace, NSWorkspace.screensDidSleepNotification, .sleep),
                (workspace, NSWorkspace.sessionDidResignActiveNotification, .inactive)]
            let tokens = registrations.map { center, name, event in
                (center, center.addObserver(forName:name,object:nil,queue:.main) { _ in receive(event) })
            }
            return { for (center,token) in tokens { center.removeObserver(token) } }
        }, everySecond: { tick in
            let timer = Timer(timeInterval:1,repeats:true) { _ in tick() }
            RunLoop.main.add(timer,forMode:.common)
            return { timer.invalidate() }
        }, present: { session, actions in
            ScreenToolsPresentation(validDisplay: { display in
                NSApp.isActive && NSScreen.screens.contains { GlowDisplay.id($0) == display.id && $0.frame == display.frame }
            }, captureFocus: {
                let previousWindow = NSApp.keyWindow
                let previousResponder = previousWindow?.firstResponder
                return { [weak previousWindow, weak previousResponder] in
                    if NSApp.isActive, let previousWindow, previousWindow.isVisible {
                        previousWindow.makeKeyAndOrderFront(nil)
                        if let previousResponder { previousWindow.makeFirstResponder(previousResponder) }
                    }
                }
            }, show: { state, actions in
                let window = ScreenToolsWindow(session: state, actions: actions)
                window.makeKeyAndOrderFront(nil); window.makeFirstResponder(window.contentView)
                return .init(update: { window.overlay.update($0) }, close: { _ in window.close() })
            }).present(session, actions)
        }, watchKey: { receive in
            let monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
                receive(event.keyCode,event.modifierFlags) ? nil : event
            }
            return { if let monitor { NSEvent.removeMonitor(monitor) } }
        }))
    }
}

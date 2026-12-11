import AppKit
import BatteryBarCore

/// B10: shows an alert as a glow along the screen edges.
protocol GlowService: AnyObject {
    /// Shows the plan on the chosen displays now; replaces a glow still showing.
    /// Returns false when nothing could be shown (displays asleep, session inactive, no display).
    @discardableResult func show(_ plan: GlowPlan) -> Bool
    func hideAll()
}

/// A display as the glow needs it: its number and its frame in screen coordinates.
struct GlowDisplay: Equatable {
    let id: UInt32
    let frame: CGRect
}

extension GlowDisplay {
    /// The display's number as AppKit reports it, or nil when it has none.
    static func id(_ screen: NSScreen) -> UInt32? {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }
    init?(_ screen: NSScreen) {
        guard let id = Self.id(screen) else { return nil }
        self.init(id: id, frame: screen.frame)
    }
}

/// Owns the glow windows: one per chosen display while a glow shows, none between
/// glows. Learns display sleep and the session's state from the system's own
/// notifications; never polls.
final class ScreenGlowPresenter: GlowService {
    private let displays: () -> [GlowDisplay]
    private let pointerDisplay: () -> UInt32?
    private let mainDisplay: () -> UInt32?
    private let schedule: (Double, @escaping () -> Void) -> () -> Void
    private let makeWindow: (GlowDisplay) -> ScreenGlowWindow
    private var tokens: [(NotificationCenter, NSObjectProtocol)] = []
    private(set) var screensAsleep = false
    private(set) var sessionInactive = false
    private(set) var live: [UInt32: ScreenGlowWindow] = [:]
    /// Ends the glow showing now; a newer glow cancels it.
    private var cancelEnd: (() -> Void)?

    init(displays: @escaping () -> [GlowDisplay], pointerDisplay: @escaping () -> UInt32?,
         mainDisplay: @escaping () -> UInt32?, schedule: @escaping (Double, @escaping () -> Void) -> () -> Void,
         workspace: NotificationCenter = NSWorkspace.shared.notificationCenter, application: NotificationCenter = .default,
         makeWindow: @escaping (GlowDisplay) -> ScreenGlowWindow = { ScreenGlowWindow(display: $0) }) {
        self.displays = displays; self.pointerDisplay = pointerDisplay; self.mainDisplay = mainDisplay
        self.schedule = schedule; self.makeWindow = makeWindow
        watch(workspace, NSWorkspace.screensDidSleepNotification) { $0.screensAsleep = true; $0.hideAll() }
        watch(workspace, NSWorkspace.screensDidWakeNotification) { $0.screensAsleep = false }
        watch(workspace, NSWorkspace.sessionDidResignActiveNotification) { $0.sessionInactive = true; $0.hideAll() }
        watch(workspace, NSWorkspace.sessionDidBecomeActiveNotification) { $0.sessionInactive = false }
        watch(application, NSApplication.didChangeScreenParametersNotification) { $0.displaysChanged() }
    }
    deinit {
        for (center, token) in tokens { center.removeObserver(token) }
        hideAll()
    }
    private func watch(_ center: NotificationCenter, _ name: Notification.Name, _ handle: @escaping (ScreenGlowPresenter) -> Void) {
        let token = center.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
            if let self { handle(self) }
        }
        tokens.append((center, token))
    }

    @discardableResult func show(_ plan: GlowPlan) -> Bool {
        guard !screensAsleep, !sessionInactive else { return false }
        let all = displays()
        let chosen: [GlowDisplay]
        if plan.everyDisplay {
            chosen = all
        } else {
            // The pointer's display, else the main one (macOS always reports a pointer).
            let pointer = pointerDisplay(), main = mainDisplay()
            let one = all.first { $0.id == pointer } ?? all.first { $0.id == main } ?? all.first
            chosen = one.map { [$0] } ?? []
        }
        guard !chosen.isEmpty else { return false }
        cancelEnd?()
        cancelEnd = nil
        // A glow still showing is replaced in place: never two windows on one display.
        let ids = Set(chosen.map(\.id))
        for (id, window) in live where !ids.contains(id) { window.close(); live.removeValue(forKey: id) }
        for display in chosen {
            let window = live[display.id] ?? makeWindow(display)
            if window.frame != display.frame { window.setFrame(display.frame, display: false) }
            live[display.id] = window
            window.run(plan)
            window.orderFrontRegardless()
        }
        cancelEnd = schedule(plan.duration) { [weak self] in
            self?.cancelEnd = nil
            self?.closeAll()
        }
        return true
    }
    func hideAll() {
        cancelEnd?()
        cancelEnd = nil
        closeAll()
    }
    private func closeAll() {
        for window in live.values { window.close() }
        live.removeAll()
    }
    /// A display that went away loses its window; one that changed size is covered again.
    private func displaysChanged() {
        let current = Dictionary(displays().map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for (id, window) in live {
            if let display = current[id] {
                if window.frame != display.frame { window.setFrame(display.frame, display: false); window.layoutEdges() }
            } else {
                window.close()
                live.removeValue(forKey: id)
            }
        }
    }
}

/// One display's glow: a clear, borderless window over everything, which takes no
/// mouse, focus or Space of its own, with a gradient along each edge.
class ScreenGlowWindow: NSWindow {
    private(set) var plan: GlowPlan?
    /// How far the glow reaches in from each edge, in points.
    private(set) var edgeWidth: CGFloat = 0
    private(set) var edgeOpacity: Float = 0
    /// Bottom, top, left and right.
    private(set) var edges: [CAGradientLayer] = []
    /// The layer that fades the whole glow in and out.
    var glowLayer: CALayer? { contentView?.layer }

    init(display: GlowDisplay) {
        super.init(contentRect: display.frame, styleMask: [.borderless], backing: .buffered, defer: true)
        isReleasedWhenClosed = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = true
        level = .screenSaver
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        animationBehavior = .none
        let view = NSView(frame: CGRect(origin: .zero, size: display.frame.size))
        view.wantsLayer = true
        view.autoresizingMask = [.width, .height]
        contentView = view
        // Whatever the strength, the window shows nothing until it runs.
        view.layer?.opacity = 0
        edges = (0..<4).map { _ in
            let edge = CAGradientLayer()
            view.layer?.addSublayer(edge)
            return edge
        }
    }
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    static func color(for meaning: GlowMeaning) -> NSColor {
        switch meaning {
        case .attention: return .systemRed
        case .change: return .systemOrange
        case .good: return .systemGreen
        }
    }
    /// Width as a share of the display's shorter side, and opacity (data-model section 8).
    static func look(_ strength: GlowStrength) -> (share: CGFloat, opacity: Float) {
        switch strength {
        case .subtle: return (0.06, 0.6)
        case .medium: return (0.12, 0.8)
        case .bold: return (0.20, 0.95)
        }
    }
    static let fadeIn: Double = 0.3
    static let fadeOut: Double = 1.2
    /// Bold dips to this share of its strength once, halfway.
    static let pulse: Double = 0.55

    /// Draws the plan and starts it: a fade in, a hold and a fade out, or with
    /// Reduce Motion a still glow that only fades out.
    func run(_ plan: GlowPlan) {
        self.plan = plan
        let look = Self.look(plan.strength)
        edgeOpacity = look.opacity
        // Resolve the system colour for this window's appearance.
        var color = Self.color(for: plan.meaning).cgColor
        effectiveAppearance.performAsCurrentDrawingAppearance { color = Self.color(for: plan.meaning).cgColor }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for edge in edges {
            edge.colors = [color, color.copy(alpha: 0) ?? CGColor.clear]
            edge.opacity = look.opacity
        }
        layoutEdges()
        guard let layer = glowLayer else { CATransaction.commit(); return }
        layer.removeAllAnimations()
        let duration = plan.duration
        if plan.animated {
            let animation = CAKeyframeAnimation(keyPath: "opacity")
            // Never negative, so the key times stay in order whatever the duration.
            let hold = max(0, duration - Self.fadeIn - Self.fadeOut)
            var values: [Double] = [0, 1]
            var times: [Double] = [0, Self.fadeIn / duration]
            if plan.strength == .bold {
                values += [Self.pulse, 1]
                times += [(Self.fadeIn + hold / 2) / duration, (Self.fadeIn + hold) / duration]
            } else {
                values += [1]
                times += [(Self.fadeIn + hold) / duration]
            }
            values += [0]
            times += [1]
            animation.values = values
            animation.keyTimes = times.map { NSNumber(value: $0) }
            animation.duration = duration
            layer.opacity = 0
            layer.add(animation, forKey: "glow")
        } else {
            layer.opacity = 1
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 1
            fade.toValue = 0
            fade.beginTime = layer.convertTime(CACurrentMediaTime(), from: nil) + max(0, duration - Self.fadeOut)
            fade.duration = Self.fadeOut
            fade.fillMode = .forwards
            fade.isRemovedOnCompletion = false
            layer.add(fade, forKey: "fade")
        }
        CATransaction.commit()
    }
    /// Places the four gradients along the edges, colour at the edge, clear inside; the
    /// width follows the display's size, also when it changes while the glow shows.
    func layoutEdges() {
        guard edges.count == 4 else { return }
        let bounds = contentView?.bounds ?? CGRect(origin: .zero, size: frame.size)
        if let plan { edgeWidth = (min(bounds.width, bounds.height) * Self.look(plan.strength).share).rounded() }
        let w = min(edgeWidth, bounds.width / 2, bounds.height / 2)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let placements: [(CGRect, CGPoint, CGPoint)] = [
            (CGRect(x: 0, y: 0, width: bounds.width, height: w), CGPoint(x: 0.5, y: 0), CGPoint(x: 0.5, y: 1)),
            (CGRect(x: 0, y: bounds.height - w, width: bounds.width, height: w), CGPoint(x: 0.5, y: 1), CGPoint(x: 0.5, y: 0)),
            (CGRect(x: 0, y: 0, width: w, height: bounds.height), CGPoint(x: 0, y: 0.5), CGPoint(x: 1, y: 0.5)),
            (CGRect(x: bounds.width - w, y: 0, width: w, height: bounds.height), CGPoint(x: 1, y: 0.5), CGPoint(x: 0, y: 0.5))]
        for (edge, placement) in zip(edges, placements) {
            edge.frame = placement.0
            edge.startPoint = placement.1
            edge.endPoint = placement.2
        }
        CATransaction.commit()
    }
}

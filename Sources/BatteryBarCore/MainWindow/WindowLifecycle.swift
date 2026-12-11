import Foundation

public enum WindowLaunchReason: Equatable { case manual, loginItem, unknown }
public struct WindowTaskSnapshot: Equatable {
    public let taskID: String?
    public let statusText: String
    public let canStop: Bool
    public init(taskID: String?, statusText: String, canStop: Bool) {
        self.taskID = taskID; self.statusText = statusText; self.canStop = canStop
    }
}
public struct WindowLifecycleEffects {
    public var configureAccessory: () -> Void
    public var createWindow: () -> Void
    public var showAndActivate: () -> Void
    public var hideWindow: () -> Void
    public var setRendering: (Bool) -> Void
    public var beginPageBindings: () -> (() -> Void)
    public var taskSnapshot: () -> WindowTaskSnapshot
    public var presentTask: (WindowTaskSnapshot) -> Void
    public var requestStop: (String) -> Void
    /// 1.1.1 T4a: true while the open window can't be seen (minimized, hidden, another Space, covered).
    public var pauseRendering: (Bool) -> Void
    public init(configureAccessory: @escaping () -> Void, createWindow: @escaping () -> Void,
                showAndActivate: @escaping () -> Void, hideWindow: @escaping () -> Void,
                setRendering: @escaping (Bool) -> Void, beginPageBindings: @escaping () -> (() -> Void),
                taskSnapshot: @escaping () -> WindowTaskSnapshot,
                presentTask: @escaping (WindowTaskSnapshot) -> Void, requestStop: @escaping (String) -> Void,
                pauseRendering: @escaping (Bool) -> Void = { _ in }) {
        self.configureAccessory = configureAccessory; self.createWindow = createWindow
        self.showAndActivate = showAndActivate; self.hideWindow = hideWindow
        self.setRendering = setRendering; self.beginPageBindings = beginPageBindings
        self.taskSnapshot = taskSnapshot; self.presentTask = presentTask; self.requestStop = requestStop
        self.pauseRendering = pauseRendering
    }
}
/// Serial UI policy. Task state and task cancellation remain externally owned.
public final class WindowLifecycle {
    private let effects: WindowLifecycleEffects
    private var initialized = false
    private var created = false
    private var visible = false
    private var onScreen = true
    private var shutDown = false
    private var cancelBindings: (() -> Void)?

    public init(effects: WindowLifecycleEffects) { self.effects = effects }

    public func launch(_ reason: WindowLaunchReason) {
        guard !shutDown, !initialized else { return }
        configure()
        if reason == .manual { open() }
    }
    private func configure() {
        guard !initialized else { return }
        initialized = true
        effects.configureAccessory()
    }
    public func open() {
        guard !shutDown else { return }
        configure()
        if !created {
            created = true
            effects.createWindow()
        }
        if !visible {
            visible = true
            onScreen = true
            cancelBindings = effects.beginPageBindings()
            effects.setRendering(true)
        } else if !onScreen {
            // Opening a minimized or covered window means the user wants to see it.
            onScreen = true
            effects.pauseRendering(false)
        }
        refreshTask()
        effects.showAndActivate()
    }
    public func close() {
        guard visible else { return }
        visible = false
        effects.setRendering(false)
        let cancel = cancelBindings
        cancelBindings = nil
        cancel?()
        effects.hideWindow()
    }
    /// 1.1.1 T4a: while the open window can't be seen, its readings pause. Opening,
    /// closing and the page bindings are unchanged; a closed window ignores this.
    public func setOnScreen(_ onScreen: Bool) {
        guard !shutDown, visible, self.onScreen != onScreen else { return }
        self.onScreen = onScreen
        effects.pauseRendering(!onScreen)
    }
    public func refreshTask() {
        guard !shutDown, visible else { return }
        effects.presentTask(effects.taskSnapshot())
    }
    public func stopTask() {
        guard !shutDown else { return }
        let current = effects.taskSnapshot()
        if current.canStop, let id = current.taskID { effects.requestStop(id) }
    }
    public func shutdown() {
        guard !shutDown else { return }
        shutDown = true
        close()
    }
}

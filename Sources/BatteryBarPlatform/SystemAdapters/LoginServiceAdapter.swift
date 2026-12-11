import Foundation
import ServiceManagement

/// What the system reports for launching BatteryBar at login.
public enum LoginLaunchState: Equatable, Sendable {
    case enabled, requiresApproval, disabled
}

/// Outcome of one explicit Launch at Login click.
public enum LoginToggleResult: Equatable, Sendable {
    case changed
    case openedApproval
    case needsInstallation
    case failed(String)
}

/// The system login-item service. Tests inject a fake; only the live
/// adapter touches the owner's real login settings.
public protocol LoginService: AnyObject {
    var state: LoginLaunchState { get }
    func register() throws
    func unregister() throws
    func openApprovalSettings()
}

/// The live adapter over the app's own login item.
public final class SystemLoginService: LoginService {
    public init() {}
    public var state: LoginLaunchState {
        switch SMAppService.mainApp.status {
        case .enabled: return .enabled
        case .requiresApproval: return .requiresApproval
        default: return .disabled
        }
    }
    public func register() throws { try SMAppService.mainApp.register() }
    public func unregister() throws { try SMAppService.mainApp.unregister() }
    public func openApprovalSettings() { SMAppService.openSystemSettingsLoginItems() }
}

/// One Launch at Login state shared by every menu. It changes only through
/// `toggle()`, an explicit click; reading or observing never registers.
/// All state is confined to the main thread.
public final class LoginLaunchController {
    public private(set) var state: LoginLaunchState
    private let service: LoginService
    private let installed: Bool
    private var observers: [UInt64: (LoginLaunchState) -> Void] = [:]
    private var nextToken: UInt64 = 0

    public init(service: LoginService, bundleURL: URL) {
        self.service = service
        installed = Self.isInstalledCopy(bundleURL)
        state = service.state
    }

    /// The system registers the bundle at its current path, so only the copy
    /// in Applications may register; a build folder must never become a login item.
    public static func isInstalledCopy(_ bundleURL: URL) -> Bool {
        bundleURL.standardizedFileURL.path.hasPrefix("/Applications/")
    }

    /// Re-read the system state and tell every observer when it changed.
    @discardableResult public func refresh() -> LoginLaunchState {
        let current = service.state
        if current != state {
            state = current
            for handler in observers.values { handler(current) }
        }
        return current
    }

    /// The handler receives the current state at once, then every change.
    @discardableResult public func observe(_ handler: @escaping (LoginLaunchState) -> Void) -> UInt64 {
        nextToken &+= 1
        observers[nextToken] = handler
        handler(state)
        return nextToken
    }

    public func removeObserver(_ token: UInt64) { observers[token] = nil }

    /// One explicit click. Turning off is always allowed; turning on needs the installed copy.
    public func toggle() -> LoginToggleResult {
        defer { refresh() }
        do {
            switch refresh() {
            case .enabled:
                try service.unregister()
            case .requiresApproval:
                service.openApprovalSettings()
                return .openedApproval
            case .disabled:
                guard installed else { return .needsInstallation }
                try service.register()
            }
            return .changed
        } catch {
            return .failed(error.localizedDescription)
        }
    }
}

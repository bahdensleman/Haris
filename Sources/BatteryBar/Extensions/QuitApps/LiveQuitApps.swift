import AppKit

protocol QuitAppsApplication {
    var processIdentifier: Int32 { get }
    func snapshot() throws -> QuitApp?
    func terminateNormally() throws -> Bool
}
private struct RunningQuitApp: QuitAppsApplication {
    let app: NSRunningApplication
    var processIdentifier: Int32 { app.processIdentifier }
    func snapshot() throws -> QuitApp? { QuitAppsNative.snapshot(app) }
    func terminateNormally() throws -> Bool { app.terminate() }
}
/// Public libproc identity, with no process arguments or owner file reads. Never PID-only authorization.
struct QuitAppsNative {
    static func identity(_ app: NSRunningApplication) -> QuitAppIdentity? {
        let pid = app.processIdentifier
        var info = proc_bsdinfo()
        guard pid > 1, proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, Int32(MemoryLayout<proc_bsdinfo>.size)) == MemoryLayout<proc_bsdinfo>.size else { return nil }
        return identity(pid: pid, info: info, uid: getuid(), bundle: app.bundleIdentifier, launchDate: app.launchDate)
    }
    // launchDate is optional AppKit metadata, not the libproc identity clock.
    static func identity(pid: Int32, info: proc_bsdinfo, uid: UInt32, bundle: String?, launchDate: Date?) -> QuitAppIdentity? {
        guard pid > 1, info.pbi_pid == UInt32(pid), info.pbi_uid == uid, info.pbi_ruid == uid, info.pbi_svuid == uid,
              let bundle, QuitAppsController.validBundle(bundle), info.pbi_start_tvsec > 0 else { return nil }
        return .init(pid: pid, startSeconds: info.pbi_start_tvsec, startMicroseconds: info.pbi_start_tvusec, uid: info.pbi_uid, bundleID: bundle)
    }
    static func snapshot(_ app: NSRunningApplication) -> QuitApp? {
        guard !app.isTerminated, app.activationPolicy == .regular, let id = identity(app) else { return nil }
        let name = String(Fmt.sanitized(app.localizedName ?? "App").prefix(128))
        return .init(identity: id, name: name.isEmpty ? "App" : name, protected: app.processIdentifier == getpid() || app.bundleIdentifier == "com.apple.finder" || app.bundleIdentifier == Bundle.main.bundleIdentifier)
    }
    static func request(_ id: QuitAppIdentity, application: QuitAppsApplication, uid: UInt32, ownPID: Int32, ownBundle: String?) -> QuitAppResult {
        guard id.uid == uid, id.pid > 1, id.pid != ownPID, id.bundleID != ownBundle, id.bundleID != "com.apple.finder" else { return .changed }
        func matches(_ app: QuitApp?) -> Bool {
            guard let app else { return false }
            return app.identity == id && app.regular && !app.protected && QuitAppsController.validBundle(id.bundleID)
        }
        var sent = false
        do {
            guard matches(try application.snapshot()), matches(try application.snapshot()) else { return .changed }
            sent = true // Once invoked, a thrown bridge call cannot prove no request was sent.
            guard try application.terminateNormally() else { return .refused }
            // A terminated retained AppKit object can disappear here. A different identity cannot be reported as our target.
            if let after = try application.snapshot(), after.identity != id { return .sentUnclear }
            return .requested
        } catch { return sent ? .sentUnclear : .changed }
    }
    /// Signal 0 only checks that the pid exists; nothing is delivered. EPERM still means it exists.
    static func processAlive(_ pid: Int32) -> Bool? {
        guard pid > 0 else { return nil }
        if kill(pid, 0) == 0 { return true }
        switch errno { case EPERM: return true; case ESRCH: return false; default: return nil }
    }
    static func request(_ id: QuitAppIdentity) -> QuitAppResult {
        guard let app = NSRunningApplication(processIdentifier: id.pid) else { return .changed }
        return request(id, application: RunningQuitApp(app: app), uid: getuid(), ownPID: getpid(), ownBundle: Bundle.main.bundleIdentifier)
    }
}
extension QuitAppsEnvironment {
    /// `running` and `processAlive` are injectable for synthetic tests; production uses AppKit and the kernel.
    static func live(defaults: UserDefaults = .standard, running: (() -> [QuitAppsApplication])? = nil, processAlive: ((Int32) -> Bool?)? = nil) -> Self {
        let key = "quitApps.keepOpen.v1"
        let running = running ?? { NSWorkspace.shared.runningApplications.map { RunningQuitApp(app: $0) } }
        let processAlive = processAlive ?? QuitAppsNative.processAlive
        // Retain only identities actually requested; AppKit can confirm their exit even after PID reuse.
        var requested: [QuitAppIdentity: NSRunningApplication] = [:]
        return .init(uid: getuid(), ownPID: getpid(), list: { running().compactMap { try? $0.snapshot() } },
                     request: { id in
            guard let app = NSRunningApplication(processIdentifier: id.pid), QuitAppsNative.identity(app) == id else { return .changed }
            if requested.count >= 512 { requested.removeAll() }
            let result = QuitAppsNative.request(id, application: RunningQuitApp(app: app), uid: getuid(), ownPID: getpid(), ownBundle: Bundle.main.bundleIdentifier)
            if result == .requested || result == .sentUnclear { requested[id] = app }
            return result
        }, watch: { changed in
            let center = NSWorkspace.shared.notificationCenter
            let tokens = [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification].map {
                center.addObserver(forName: $0, object: nil, queue: .main) { _ in changed() }
            }
            return { tokens.forEach(center.removeObserver) }
        }, loadExclusions: {
            guard let object = defaults.object(forKey: key) else { return nil }
            guard let data = object as? Data else { throw CocoaError(.coderReadCorrupt) }; return data
        }, saveExclusions: { data in
            defaults.set(data, forKey: key)
            guard defaults.data(forKey: key) == data else { throw CocoaError(.fileWriteUnknown) }
        }, hasExited: { requested[$0]?.isTerminated }, ownBundleID: Bundle.main.bundleIdentifier, afterDelay: { delay, action in DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: action) }, isInstalled: { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) != nil }, isAlive: { pid in
            // Unfiltered: an app that turned accessory or failed identity validation is still present.
            running().contains { $0.processIdentifier == pid } ? true : processAlive(pid)
        })
    }
}

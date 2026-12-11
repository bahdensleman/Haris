import Foundation

struct QuitAppIdentity: Hashable {
    let pid: Int32
    let startSeconds: UInt64
    let startMicroseconds: UInt64
    let uid: UInt32
    let bundleID: String
}
struct QuitApp: Equatable {
    let identity: QuitAppIdentity
    let name: String
    var regular = true
    var protected = false
}
enum QuitAppResult: String { case sentUnclear = "Request sent, state unclear", notListed = "No longer listed", requested = "Request sent", closed = "Closed", stillOpen = "Still open", refused = "Request refused", changed = "App changed — refresh" }
struct QuitAppsConfirmation: Equatable {
    let id: UUID; let apps: [QuitApp]
    var duplicateNames = Set<String>()
    var duplicateBundles = Set<String>()
    var labels: [String] { apps.map { app in
        if duplicateBundles.contains(app.name + "|" + app.identity.bundleID) { return "\(app.name) (pid \(app.identity.pid))" }
        return duplicateNames.contains(app.name) || apps.filter { $0.name == app.name }.count > 1 ? "\(app.name) (\(app.identity.bundleID))" : app.name
    } }
}
struct QuitAppsEnvironment {
    var uid: UInt32
    var ownPID: Int32
    var list: () throws -> [QuitApp]
    var request: (QuitAppIdentity) -> QuitAppResult
    var watch: (@escaping () -> Void) -> () -> Void
    var loadExclusions: () throws -> Data?
    var saveExclusions: (Data) throws -> Void
    var hasExited: (QuitAppIdentity) -> Bool? = { _ in nil }
    var ownBundleID: String? = nil
    var afterDelay: (Double, @escaping () -> Void) -> Void = { _, _ in }
    var isInstalled: (String) -> Bool? = { _ in nil }
    /// Unfiltered presence of a pid (nil when unknown); never an authorization signal.
    var isAlive: (Int32) -> Bool? = { _ in nil }
}
/// Main-thread owner. An immutable confirmation grants one normal quit request per exact identity.
final class QuitAppsController {
    private(set) var apps: [QuitApp] = []
    private(set) var selected = Set<QuitAppIdentity>()
    private(set) var exclusions = Set<String>()
    private(set) var results: [QuitAppIdentity: QuitAppResult] = [:]
    private(set) var lastTargets: [QuitApp] = []
    private(set) var confirmation: QuitAppsConfirmation?
    private(set) var available = false
    private(set) var message = "Choose apps to close normally."
    var onChange: () -> Void = {}
    private let environment: QuitAppsEnvironment
    private var attached = false
    private var generation = UUID()
    private var stopWatch: (() -> Void)?
    private var pollGeneration = UUID()
    private(set) var polling = false
    private var unreadableExclusions = false
    private var storageValid = false
    init(environment: QuitAppsEnvironment) { self.environment = environment }
    deinit { stopWatch?() }
    static func validBundle(_ id: String) -> Bool {
        !id.isEmpty && id.utf8.count <= 255 && id.contains(".") && id.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "-") }
    }
    func isEligible(_ app: QuitApp) -> Bool {
        app.regular && !app.protected && app.identity.pid > 1 && app.identity.pid != environment.ownPID &&
        app.identity.uid == environment.uid && app.identity.startSeconds > 0 && Self.validBundle(app.identity.bundleID) &&
        app.identity.bundleID != environment.ownBundleID && app.identity.bundleID != "com.apple.finder" && !exclusions.contains(app.identity.bundleID)
    }
    func attach() {
        guard !attached else { return }; attached = true; generation = UUID()
        do {
            let data = try environment.loadExclusions()
            if let data {
                guard data.count <= 32768 else { throw CocoaError(.coderReadCorrupt) }
                let values = try JSONDecoder().decode([String].self, from: data)
                guard values.count <= 100, values.allSatisfy(Self.validBundle) else { throw CocoaError(.coderReadCorrupt) }
                exclusions = Set(values)
            } else { exclusions = [] }
            storageValid = true; unreadableExclusions = false
        } catch { storageValid = true; unreadableExclusions = true; exclusions = [] }
        refresh()
        let token = generation
        let stop = environment.watch { [weak self] in
            guard let self, attached, generation == token else { return }; refresh()
        }
        if attached && generation == token { stopWatch = stop } else { stop() }
    }
    func detach() {
        attached = false; generation = UUID(); pollGeneration = UUID(); polling = false; confirmation = nil; selected = []; available = false
        let stop = stopWatch; stopWatch = nil; stop?(); onChange()
    }
    private func readApps() throws -> [QuitApp] { filtered(try environment.list()) }
    private func filtered(_ list: [QuitApp]) -> [QuitApp] {
        var seen = Set<Int32>()
        return list.prefix(512).filter { app in
            let id = app.identity
            return app.regular && !app.protected && id.pid > 1 && id.pid != environment.ownPID && id.uid == environment.uid &&
                id.startSeconds > 0 && Self.validBundle(id.bundleID) && id.bundleID != environment.ownBundleID && id.bundleID != "com.apple.finder" && seen.insert(id.pid).inserted
        }.sorted { ($0.name, $0.identity.pid) < ($1.name, $1.identity.pid) }
    }
    func refresh() {
        guard attached else { return }
        do {
            apps = try readApps(); available = storageValid
            let active = Set(apps.map(\.identity))
            let targetGone = confirmation?.apps.contains { !active.contains($0.identity) } == true
            selected.formIntersection(active)
            if targetGone { confirmation = nil }
            for (id, result) in results where result == .requested || result == .stillOpen || result == .sentUnclear {
                results[id] = environment.hasExited(id) == true ? .closed : (result == .sentUnclear ? .sentUnclear : (active.contains(id) ? .stillOpen : .requested))
            }
            if polling { /* Keep the request outcome until the bounded poll resolves. */ }
            else if unreadableExclusions { message = "The keep-open list could not be read. Starting with an empty list; add an app to save it." }
            else if storageValid { message = targetGone ? "A selected app is no longer running. Nothing was quit." : "Select apps, then review. Nothing is forced; an app may ask you to save." }
        } catch { apps = []; selected = []; confirmation = nil; available = false; message = "Could not read running apps. Refresh to try again." }
        onChange()
    }
    func select(_ id: QuitAppIdentity, _ value: Bool) {
        guard attached, available, let app = apps.first(where: { $0.identity == id }), isEligible(app) else { return }
        confirmation = nil
        if value { selected.insert(id) } else { selected.remove(id) }; onChange()
    }
    var keepOpenSummary: String { "Keep open · \(exclusions.count) \(exclusions.count == 1 ? "app" : "apps")" }
    func keepOpen(_ id: QuitAppIdentity, _ value: Bool) {
        guard attached, available, apps.contains(where: { $0.identity == id }) else { return }
        guard !unreadableExclusions || value else { return }
        confirmation = nil; selected.remove(id)
        var next = exclusions
        if value && next.count >= 100 { next = next.filter { environment.isInstalled($0) != false } }
        if value { next.insert(id.bundleID) } else { next.remove(id.bundleID) }
        guard next.count <= 100 else { message = "Keep-open list is full (100 apps)."; onChange(); return }
        do { try environment.saveExclusions(try JSONEncoder().encode(next.sorted())); exclusions = next; unreadableExclusions = false; message = "Keep-open list saved." }
        catch { storageValid = false; available = false; selected = []; message = "Could not save your keep-open list. Quitting is disabled." }
        onChange()
    }
    func displayName(_ app: QuitApp) -> String {
        if apps.filter({$0.name == app.name && $0.identity.bundleID == app.identity.bundleID}).count > 1 { return "\(app.name) (pid \(app.identity.pid))" }
        return apps.filter({$0.name == app.name}).count > 1 ? "\(app.name) (\(app.identity.bundleID))" : app.name
    }
    func review() {
        guard attached, available else { return }
        let targets = apps.filter { selected.contains($0.identity) && isEligible($0) }
        confirmation = targets.isEmpty ? nil : .init(id: UUID(), apps: targets, duplicateNames: Set(apps.filter { app in apps.filter { $0.name == app.name }.count > 1 }.map(\.name)), duplicateBundles: Set(apps.filter { app in apps.filter { $0.name == app.name && $0.identity.bundleID == app.identity.bundleID }.count > 1 }.map { $0.name + "|" + $0.identity.bundleID })); onChange()
    }
    private func poll(_ id: UUID, remaining: Int) {
        guard attached, remaining > 0, results.values.contains(where: { $0 == .requested || $0 == .stillOpen || $0 == .sentUnclear }) else { return }
        environment.afterDelay(1) { [weak self] in
            guard let self, attached, pollGeneration == id else { return }
            refresh()
            if results.values.allSatisfy({$0 == .closed}) { polling = false; message = "Closed. The requested apps have exited."; onChange() }
            else if !results.values.contains(where: { $0 == .requested || $0 == .stillOpen || $0 == .sentUnclear }) { polling = false; message = outcomeSummary; onChange() }
            else if remaining == 1 { polling = false; message = "Still running or unconfirmed. Nothing is forced."; onChange() }
            else { poll(id, remaining: remaining - 1) }
        }
    }
    /// Mixed final outcomes, for example "1 closed, 1 refused."
    private var outcomeSummary: String {
        let parts = [(QuitAppResult.closed, "closed"), (.refused, "refused"), (.changed, "changed — refresh"), (.notListed, "no longer listed")].compactMap { result, word in
            let count = results.values.filter { $0 == result }.count
            return count > 0 ? "\(count) \(word)" : nil
        }
        return parts.joined(separator: ", ") + ". Nothing is forced."
    }
    func cancelConfirmation() { confirmation = nil; onChange() }
    func confirm(_ id: UUID) {
        guard attached, available, let pending = confirmation, pending.id == id else { return }
        confirmation = nil; selected = []; results = [:]; lastTargets = pending.apps
        let token = generation
        for app in pending.apps {
            guard attached, available, generation == token else { break }
            let rawApps = try? environment.list()
            let currentApps = rawApps.map(filtered)
            guard let current = currentApps?.first(where: { $0.identity == app.identity }), isEligible(current) else {
                // Presence is judged without eligibility filters: a pid that is alive but no longer eligible (accessory, other user, protected) has changed, not vanished.
                let alive = environment.isAlive(app.identity.pid), listed = rawApps.map { list in list.contains { $0.identity.pid == app.identity.pid } }
                results[app.identity] = alive == true || listed == true || (alive == nil && listed == nil) ? .changed : .notListed
                continue
            }
            // The native port repeats identity/ownership validation at the actual termination boundary.
            results[app.identity] = environment.request(app.identity)
        }
        pollGeneration = UUID(); polling = results.values.contains { $0 == .requested || $0 == .sentUnclear }; poll(pollGeneration, remaining: 10)
        message = "Quit requests sent where allowed. Save dialogs or still-open apps are never forced. Refresh to check."; onChange()
    }
}

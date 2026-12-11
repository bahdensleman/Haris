import Foundation
import BatteryBarCore

struct TopbarRate: Equatable {
    let requested: Double
    let effective: Double
    let minimum: Double
    let onDemandOnly: Bool
}
struct TopbarSnapshot: Equatable {
    let schema: PreferencesSchema
    let revision: UInt64
    let rates: [SourceID: TopbarRate]
    var networkUnit: NetworkUnit { NetworkUnit(rawValue: schema.networkUnit) ?? .bytes }
    var temperatureUnit: TemperatureUnit { TemperatureUnit(rawValue: schema.temperature) ?? .celsius }
    var byteUnits: ByteUnits { ByteUnits(schema) }
}
protocol TopbarCommands: AnyObject {
    var snapshot: TopbarSnapshot { get }
    func setNetworkUnit(_ unit: NetworkUnit, expectedRevision: UInt64) throws
    func setTemperatureUnit(_ unit: TemperatureUnit, expectedRevision: UInt64) throws
    func setVisible(_ category: String, visible: Bool, expectedRevision: UInt64) throws
    func setInterval(_ source: SourceID, requested: Double, expectedRevision: UInt64) throws
    func observe(_ receive: @escaping (UInt64, TopbarSnapshot) -> Void) -> UInt64?
    func removeObserver(_ token: UInt64)
}
enum TopbarCommandFailure: Error, Equatable { case unavailable, busy }

enum MenuBarMode: String, CaseIterable { case separate, combined }
extension TopbarSnapshot {
    var mode: MenuBarMode { MenuBarMode(rawValue: schema.mode) ?? .separate }
}
/// Menu-bar mode commands, kept apart from TopbarCommands so existing conformers stay valid.
protocol MenuBarModeCommands: TopbarCommands {
    func setMode(_ mode: MenuBarMode, expectedRevision: UInt64) throws
    /// Store keys in display order; Store validation rejects empty, unknown or duplicate keys.
    func setCombinedOrder(_ categories: [String], expectedRevision: UInt64) throws
}

/// How the app's windows and menus look.
enum AppAppearance: String, CaseIterable { case system, light, dark }
extension TopbarSnapshot {
    var appearance: AppAppearance { AppAppearance(rawValue: schema.appearance) ?? .system }
}
/// General settings for the Settings page, kept apart so existing conformers stay valid.
protocol GeneralSettingsCommands: TopbarCommands {
    func setAppearance(_ appearance: AppAppearance, expectedRevision: UInt64) throws
    func setMemoryUnit(_ unit: ByteUnit, expectedRevision: UInt64) throws
    func setStorageUnit(_ unit: ByteUnit, expectedRevision: UInt64) throws
    /// Appearance and units back to their defaults in one change; nothing else.
    func restoreGeneralDefaults(expectedRevision: UInt64) throws
}

/// Main-thread command owner. Publication follows persistence and projection;
/// shutdown waits for any synchronous command to finish before releasing its UI.
final class TopbarController: MenuBarModeCommands, GeneralSettingsCommands {
    private let store: PreferencesStore
    private let runtime: MenuMonitoringRuntime
    private var projectVisibility: ((PreferencesSchema) -> Void)?
    private var completedSnapshot: TopbarSnapshot
    private var commandInProgress = false
    private var stopping = false
    private var afterCommandShutdown: (() -> Void)?
    private var observers: [UInt64: (UInt64, TopbarSnapshot) -> Void] = [:]
    private var nextObserver: UInt64 = 0
    init(store: PreferencesStore, runtime: MenuMonitoringRuntime,
         projectVisibility: @escaping (PreferencesSchema) -> Void) {
        precondition(Thread.isMainThread && store.live != nil)
        self.store = store; self.runtime = runtime; self.projectVisibility = projectVisibility
        completedSnapshot = Self.makeSnapshot(schema: store.live!, revision: store.revision)
    }
    var snapshot: TopbarSnapshot {
        precondition(Thread.isMainThread)
        return completedSnapshot
    }
    private static func makeSnapshot(schema: PreferencesSchema, revision: UInt64) -> TopbarSnapshot {
        let rates = Dictionary(uniqueKeysWithValues: SourceID.allCases.map { source in
            let capability = SourceCapability.forSource(source)
            let requested = schema.intervals[source.rawValue]!
            return (source, TopbarRate(requested: requested,
                effective: capability.effectiveInterval(requested: requested)!,
                minimum: capability.minimumInterval, onDemandOnly: capability.onDemandOnly))
        })
        return TopbarSnapshot(schema: schema, revision: revision, rates: rates)
    }
    func setVisible(_ category: String, visible: Bool, expectedRevision: UInt64) throws {
        try beginCommand()
        defer { finishCommand() }
        try store.setVisible(category, visible: visible, expectedRevision: expectedRevision)
        projectVisibility?(store.live!)
        publish()
    }
    func setInterval(_ source: SourceID, requested: Double, expectedRevision: UInt64) throws {
        try beginCommand()
        defer { finishCommand() }
        guard requested.isFinite && requested > 0 else { throw PreferencesFailure.invalidSchema }
        try store.update(.interval(source, requested), expectedRevision: expectedRevision)
        precondition(runtime.configure(intervals: store.live!.intervals),
                     "A committed Store schema must be a complete valid runtime configuration")
        publish()
    }
    func setNetworkUnit(_ unit: NetworkUnit, expectedRevision: UInt64) throws {
        try beginCommand()
        defer { finishCommand() }
        try store.update(.networkUnit(unit.rawValue), expectedRevision: expectedRevision)
        publish()
    }
    func setTemperatureUnit(_ unit: TemperatureUnit, expectedRevision: UInt64) throws {
        try beginCommand()
        defer { finishCommand() }
        try store.update(.temperature(unit.rawValue), expectedRevision: expectedRevision)
        publish()
    }
    func setMode(_ mode: MenuBarMode, expectedRevision: UInt64) throws {
        try beginCommand()
        defer { finishCommand() }
        try store.update(.mode(mode.rawValue), expectedRevision: expectedRevision)
        projectVisibility?(store.live!)
        publish()
    }
    func setCombinedOrder(_ categories: [String], expectedRevision: UInt64) throws {
        try beginCommand()
        defer { finishCommand() }
        try store.update(.combinedOrder(categories), expectedRevision: expectedRevision)
        projectVisibility?(store.live!)
        publish()
    }
    func setMemoryUnit(_ unit: ByteUnit, expectedRevision: UInt64) throws {
        try beginCommand()
        defer { finishCommand() }
        try store.update(.memoryUnit(unit.rawValue), expectedRevision: expectedRevision)
        publish()
    }
    func setStorageUnit(_ unit: ByteUnit, expectedRevision: UInt64) throws {
        try beginCommand()
        defer { finishCommand() }
        try store.update(.capacityUnit(unit.rawValue), expectedRevision: expectedRevision)
        publish()
    }
    func setAppearance(_ appearance: AppAppearance, expectedRevision: UInt64) throws {
        try beginCommand()
        defer { finishCommand() }
        try store.update(.appearance(appearance.rawValue), expectedRevision: expectedRevision)
        publish()
    }
    func restoreGeneralDefaults(expectedRevision: UInt64) throws {
        try beginCommand()
        defer { finishCommand() }
        try store.update(.restoreGeneralDefaults, expectedRevision: expectedRevision)
        publish()
    }
    private func beginCommand() throws {
        precondition(Thread.isMainThread)
        guard !stopping, !runtime.isStopped else { throw TopbarCommandFailure.unavailable }
        guard !commandInProgress else { throw TopbarCommandFailure.busy }
        commandInProgress = true
    }
    private func finishCommand() {
        commandInProgress = false
        if stopping { finishShutdown() }
    }
    func observe(_ receive: @escaping (UInt64, TopbarSnapshot) -> Void) -> UInt64? {
        precondition(Thread.isMainThread)
        guard !stopping, !runtime.isStopped else { return nil }
        nextObserver &+= 1
        let token = nextObserver
        observers[token] = receive
        receive(token, snapshot)
        return token
    }
    func removeObserver(_ token: UInt64) {
        precondition(Thread.isMainThread)
        observers.removeValue(forKey: token)
    }
    private func publish() {
        completedSnapshot = Self.makeSnapshot(schema: store.live!, revision: store.revision)
        let published = completedSnapshot
        for token in Array(observers.keys) {
            observers[token]?(token, published)
        }
    }
    /// Refuse new work immediately, but preserve the projection while a committed
    /// command still needs it. AppDelegate supplies the once-only teardown here.
    func shutdown(afterCommands: @escaping () -> Void = {}) {
        precondition(Thread.isMainThread)
        guard !stopping else { return }
        stopping = true
        observers.removeAll()
        afterCommandShutdown = afterCommands
        if !commandInProgress { finishShutdown() }
    }
    private func finishShutdown() {
        projectVisibility = nil
        let completion = afterCommandShutdown
        afterCommandShutdown = nil
        completion?()
    }
}

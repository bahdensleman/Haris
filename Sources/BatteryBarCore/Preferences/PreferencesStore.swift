import Foundation
public struct PreferencesSchema: Codable, Equatable {
    public static let categories = ["cpu", "gpu", "memory", "disk", "network", "sensors", "battery"]
    public var version = 1
    public var visible = categories
    public var legacyHidden: [String] = []
    public var temperature = "celsius"
    public var networkUnit = "bytes"
    public var memoryUnit = "binary"
    public var capacityUnit = "decimal"
    public var loginPreference = false
    public var appearance = "system"
    public var mode = "separate"
    public var separateOrder = categories
    public var combinedOrder = categories
    public var intervals: [String: Double] = Dictionary(uniqueKeysWithValues: SourceID.allCases.map { ($0.rawValue, SourceCapability.forSource($0).minimumInterval) })
    public init() {}
}
/// Platform owns the exact opaque snapshot and persistence transaction.
public protocol PreferencesPersistence: AnyObject {
    func capture() throws -> Data
    func loadEnvelope() throws -> Data?
    func legacyHidden() throws -> [String]
    func legacySettings() throws -> [String: String]
    func stage(_ envelope: Data) throws
    func validateStaged(_ envelope: Data) throws
    func commit(_ envelope: Data) throws
    func restore(_ snapshot: Data) throws
}
public enum PreferencesFailure: Error, Equatable { case unsupportedSchema, invalidSchema, persistence, recoveryRequired, lastVisible, unknownCategory, staleRevision }
/// Confine a store and its persistence port to one serial owner. No native actions occur here.
public final class PreferencesStore {
    public private(set) var live: PreferencesSchema?
    public private(set) var revision: UInt64 = 0
    public private(set) var recoveryRequired = false
    public private(set) var recoverySnapshot: Data?
    private var reloadBlocked = false
    private let persistence: PreferencesPersistence
    public init(persistence: PreferencesPersistence) { self.persistence = persistence }
    private func writable() throws { if recoveryRequired || reloadBlocked { throw PreferencesFailure.recoveryRequired } }
    private func validate(_ schema: PreferencesSchema) throws {
        guard schema.version == 1 else { throw PreferencesFailure.unsupportedSchema }
        let ids = Set(PreferencesSchema.categories)
        func uniqueKnown(_ values: [String]) -> Bool { !values.isEmpty && Set(values).count == values.count && Set(values).isSubset(of: ids) }
        guard uniqueKnown(schema.visible), uniqueKnown(schema.separateOrder), Set(schema.separateOrder) == ids,
              uniqueKnown(schema.combinedOrder), ["celsius", "fahrenheit"].contains(schema.temperature),
              ["bytes", "bits"].contains(schema.networkUnit), ["system", "light", "dark"].contains(schema.appearance),
              ["separate", "combined"].contains(schema.mode),
              ["binary", "decimal"].contains(schema.memoryUnit), ["binary", "decimal"].contains(schema.capacityUnit),
              Set(schema.intervals.keys) == Set(SourceID.allCases.map(\.rawValue)),
              schema.intervals.values.allSatisfy({ $0.isFinite && $0 > 0 }) else { throw PreferencesFailure.invalidSchema }
    }
    public func open() throws {
        guard !recoveryRequired else { throw PreferencesFailure.recoveryRequired }
        let wasBlocked = reloadBlocked
        reloadBlocked = true
        try loadValidated(wasBlocked: wasBlocked)
        reloadBlocked = false
    }
    private func loadValidated(wasBlocked: Bool) throws {
        if let bytes = try persistence.loadEnvelope() {
            let schema: PreferencesSchema
            do {
                // Inspect the version before decoding the complete schema, so future
                // schemas are refused even when their fields differ from version one.
                let object = try JSONSerialization.jsonObject(with: bytes) as? [String: Any]
                guard let version = object?["version"] as? Int else { throw PreferencesFailure.invalidSchema }
                guard version == 1 else { throw PreferencesFailure.unsupportedSchema }
                schema = try JSONDecoder().decode(PreferencesSchema.self, from: bytes)
            } catch let failure as PreferencesFailure { throw failure }
              catch { throw PreferencesFailure.invalidSchema }
            try validate(schema)
            if live != schema || wasBlocked { revision += 1 }
            live = schema
            return
        }
        var schema = PreferencesSchema()
        schema.legacyHidden = try persistence.legacyHidden()
        let mapping = ["CPU": "cpu", "GPU": "gpu", "RAM": "memory", "Disk": "disk", "Network": "network", "Sensors": "sensors", "Battery": "battery"]
        let hidden = Set(schema.legacyHidden.compactMap { mapping[$0] })
        schema.visible = PreferencesSchema.categories.filter { !hidden.contains($0) }
        if schema.visible.isEmpty { schema.visible = PreferencesSchema.categories }
        let settings = try persistence.legacySettings()
        if let value = settings["temperature"], ["celsius", "fahrenheit"].contains(value) { schema.temperature = value }
        if let value = settings["networkUnit"], ["bytes", "bits"].contains(value) { schema.networkUnit = value }
        if let value = settings["appearance"], ["system", "light", "dark"].contains(value) { schema.appearance = value }
        if let value = settings["mode"], ["separate", "combined"].contains(value) { schema.mode = value }
        if let value = settings["memoryUnit"], ["binary", "decimal"].contains(value) { schema.memoryUnit = value }
        if let value = settings["capacityUnit"], ["binary", "decimal"].contains(value) { schema.capacityUnit = value }
        if let value = settings["loginPreference"], ["true", "false"].contains(value) { schema.loginPreference = value == "true" }
        for source in SourceID.allCases {
            if let raw = settings[source.rawValue], let rate = Double(raw), rate.isFinite && rate > 0 { schema.intervals[source.rawValue] = rate }
        }
        try transact(schema)
    }
    private func transact(_ schema: PreferencesSchema) throws {
        try validate(schema)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let bytes = try encoder.encode(schema), original = try persistence.capture()
        do {
            try persistence.stage(bytes); try persistence.validateStaged(bytes); try persistence.commit(bytes)
        } catch {
            do { try persistence.restore(original) }
            catch { recoverySnapshot = original; recoveryRequired = true; throw PreferencesFailure.recoveryRequired }
            throw PreferencesFailure.persistence
        }
        live = schema; revision += 1
    }
    private func draft(_ expectedRevision: UInt64) throws -> PreferencesSchema {
        try writable()
        guard revision == expectedRevision else { throw PreferencesFailure.staleRevision }
        guard let live else { throw PreferencesFailure.invalidSchema }; return live
    }
    public func setVisible(_ id: String, visible: Bool, expectedRevision: UInt64) throws {
        var schema = try draft(expectedRevision)
        guard PreferencesSchema.categories.contains(id) else { throw PreferencesFailure.unknownCategory }
        if visible { if !schema.visible.contains(id) { schema.visible.append(id) } }
        else { guard schema.visible != [id] else { throw PreferencesFailure.lastVisible }; schema.visible.removeAll { $0 == id } }
        try transact(schema)
    }
    public func update(_ command: PreferencesCommand, expectedRevision: UInt64) throws {
        var schema = try draft(expectedRevision)
        switch command {
        case .memoryUnit(let value): schema.memoryUnit = value
        case .capacityUnit(let value): schema.capacityUnit = value
        case .loginPreference(let value): schema.loginPreference = value
        case .temperature(let value): schema.temperature = value
        case .networkUnit(let value): schema.networkUnit = value
        case .appearance(let value): schema.appearance = value
        case .mode(let value): schema.mode = value
        case .interval(let source, let value): schema.intervals[source.rawValue] = value
        case .separateOrder(let value): schema.separateOrder = value
        case .combinedOrder(let value): schema.combinedOrder = value
        case .restoreGeneralDefaults:
            let defaults = PreferencesSchema()
            schema.appearance = defaults.appearance
            schema.temperature = defaults.temperature
            schema.networkUnit = defaults.networkUnit
            schema.memoryUnit = defaults.memoryUnit
            schema.capacityUnit = defaults.capacityUnit
        }
        try transact(schema)
    }
}

public enum PreferencesCommand {
    case temperature(String), networkUnit(String), appearance(String), mode(String)
    case memoryUnit(String), capacityUnit(String), loginPreference(Bool)
    case interval(SourceID, Double), separateOrder([String]), combinedOrder([String])
    /// Appearance and the temperature, network, memory and storage units back to their defaults; nothing else.
    case restoreGeneralDefaults
}

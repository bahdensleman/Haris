import Foundation
import BatteryBarCore

/// Uses only the explicitly supplied domain. The owner must supply an isolated test
/// domain for fixtures; this adapter never searches UserDefaults fallback domains.
public final class PreferencesPersistenceAdapter: PreferencesPersistence {
    public enum Phase: CaseIterable { case beforeStage, afterStage, validation, nativeWrite, readback, restore }
    public enum Failure: Error { case injected, invalidNativeValue, readbackMismatch }
    public static let envelopeKey = "BatteryBar.preferences.v1"
    public static let stageKey = "BatteryBar.preferences.stage"
    public static let recoveryKey = "BatteryBar.preferences.recovery"
    private let defaults: UserDefaults
    private let domain: String
    public var fault: ((Phase) throws -> Void)?
    public private(set) var recoverySnapshot: Data?
    public init(defaults: UserDefaults, domain: String) { self.defaults = defaults; self.domain = domain }
    private func raw() -> [String: Any] { defaults.persistentDomain(forName: domain) ?? [:] }
    private func write(_ raw: [String: Any]) { defaults.setPersistentDomain(raw, forName: domain) }
    public func capture() throws -> Data {
        guard recoverySnapshot == nil else { throw Failure.invalidNativeValue }
        let snapshot = try PropertyListSerialization.data(fromPropertyList: raw(), format: .binary, options: 0)
        recoverySnapshot = snapshot
        return snapshot
    }
    public func loadEnvelope() throws -> Data? {
        let values = raw()
        // A failed rollback must also freeze a newly constructed adapter/store.
        guard values[Self.recoveryKey] == nil else { throw Failure.invalidNativeValue }
        guard let value = values[Self.envelopeKey] else { return nil }
        guard let data = value as? Data else { throw Failure.invalidNativeValue }; return data
    }
    public func legacyHidden() throws -> [String] {
        // Invalid legacy fields default independently; their original raw value remains.
        raw()["hiddenModules"] as? [String] ?? []
    }
    public func legacySettings() throws -> [String: String] {
        raw().reduce(into: [:]) { result, item in if let value = item.value as? String { result[item.key] = value } }
    }
    public func stage(_ envelope: Data) throws {
        try fault?(.beforeStage)
        var values = raw(); values[Self.stageKey] = envelope; write(values)
        try fault?(.afterStage)
    }
    public func validateStaged(_ envelope: Data) throws {
        try fault?(.validation)
        guard raw()[Self.stageKey] as? Data == envelope else { throw Failure.readbackMismatch }
    }
    public func commit(_ envelope: Data) throws {
        var values = raw(); values[Self.envelopeKey] = envelope; write(values)
        try fault?(.nativeWrite)
        try fault?(.readback)
        guard raw()[Self.envelopeKey] as? Data == envelope else { throw Failure.readbackMismatch }
        values = raw(); values.removeValue(forKey: Self.stageKey); write(values)
        guard raw()[Self.envelopeKey] as? Data == envelope, raw()[Self.stageKey] == nil else { throw Failure.readbackMismatch }
        recoverySnapshot = nil
    }
    public func restore(_ snapshot: Data) throws {
        do {
            try fault?(.restore)
            guard let values = try PropertyListSerialization.propertyList(from: snapshot, options: [], format: nil) as? [String: Any] else { throw Failure.invalidNativeValue }
            write(values)
            guard NSDictionary(dictionary: raw()).isEqual(to: values) else { throw Failure.readbackMismatch }
            recoverySnapshot = nil
        } catch {
            recoverySnapshot = snapshot
            var values = raw(); values[Self.recoveryKey] = snapshot; write(values)
            throw error
        }
    }
}

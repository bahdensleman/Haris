import Foundation
import XCTest
import BatteryBarCore
@testable import BatteryBarPlatform

final class PreferencesPersistenceTests: XCTestCase {
    func fixture(_ body: (UserDefaults, String, PreferencesPersistenceAdapter) throws -> Void) throws {
        let domain = "BatteryBar.synthetic." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        try body(defaults, domain, PreferencesPersistenceAdapter(defaults: defaults, domain: domain))
    }
    func testNativeMigrationPreservesRawTypesAbsentKeysLegacyAndAutosave() throws {
        try fixture { defaults, domain, adapter in
            let original: [String: Any] = ["hiddenModules": ["CPU", "Future", "CPU"], "temperature": "fahrenheit", "unrelated": Data([0, 255]), "NSStatusItem Preferred Position CPU": 17, "boolean": true]
            defaults.setPersistentDomain(original, forName: domain)
            let store = PreferencesStore(persistence: adapter); XCTAssertNoThrow(try store.open())
            XCTAssertEqual(store.live?.legacyHidden, ["CPU", "Future", "CPU"])
            let persisted = try XCTUnwrap(defaults.persistentDomain(forName: domain))
            for (key, value) in original { XCTAssertEqual(persisted[key] as? NSObject, value as? NSObject, key) }
            XCTAssertNil(persisted[PreferencesPersistenceAdapter.stageKey]); XCTAssertNil(persisted["networkUnit"])
            let bytes = try adapter.loadEnvelope(); try PreferencesStore(persistence: PreferencesPersistenceAdapter(defaults: defaults, domain: domain)).open()
            XCTAssertEqual(try adapter.loadEnvelope(), bytes)
        }
    }
    func testRealNativePhasesRestoreExactDomainThenRetryEqualsClean() throws {
        for phase in [PreferencesPersistenceAdapter.Phase.beforeStage, .afterStage, .validation, .nativeWrite, .readback] {
            try fixture { defaults, domain, adapter in
                let original: [String: Any] = ["hiddenModules": ["Battery", "Future", "Battery"], "unrelated": ["raw": Data([1, 2])], "appearance": 19, PreferencesPersistenceAdapter.stageKey: Data([9])]
                defaults.setPersistentDomain(original, forName: domain)
                adapter.fault = { if $0 == phase { throw PreferencesPersistenceAdapter.Failure.injected } }
                let store = PreferencesStore(persistence: adapter)
                XCTAssertThrowsError(try store.open()); XCTAssertNil(store.live); XCTAssertEqual(store.revision, 0)
                XCTAssertEqual(defaults.persistentDomain(forName: domain) as NSDictionary?, original as NSDictionary)
                adapter.fault = nil; try store.open()
                let bytes = try adapter.loadEnvelope()
                let reopened = PreferencesStore(persistence: PreferencesPersistenceAdapter(defaults: defaults, domain: domain)); try reopened.open()
                XCTAssertEqual(reopened.live, store.live); XCTAssertEqual(try adapter.loadEnvelope(), bytes)
            }
        }
    }
    func testAuthoritativeCorruptionReadbackRollbackAndRestoreFailureRecovery() throws {
        try fixture { defaults, domain, adapter in
            let store = PreferencesStore(persistence: adapter); XCTAssertNoThrow(try store.open())
            let original = defaults.persistentDomain(forName: domain), live = store.live, revision = store.revision
            adapter.fault = { phase in if phase == .readback { var raw = defaults.persistentDomain(forName: domain) ?? [:]; raw[PreferencesPersistenceAdapter.envelopeKey] = Data([0]); defaults.setPersistentDomain(raw, forName: domain) } }
            XCTAssertThrowsError(try store.update(.appearance("dark"), expectedRevision: revision))
            XCTAssertEqual(defaults.persistentDomain(forName: domain) as NSDictionary?, original as NSDictionary?)
            XCTAssertEqual(store.live, live); XCTAssertEqual(store.revision, revision)
            adapter.fault = { if $0 == .nativeWrite || $0 == .restore { throw PreferencesPersistenceAdapter.Failure.injected } }
            XCTAssertThrowsError(try store.update(.appearance("dark"), expectedRevision: revision)) { XCTAssertEqual($0 as? PreferencesFailure, .recoveryRequired) }
            XCTAssertNotNil(adapter.recoverySnapshot); XCTAssertTrue(store.recoveryRequired)
            let recreated = PreferencesStore(persistence: PreferencesPersistenceAdapter(defaults: defaults, domain: domain))
            XCTAssertThrowsError(try recreated.open()); XCTAssertNil(recreated.live)
            XCTAssertThrowsError(try store.open())
        }
    }
    func testNativeMalformedEnvelopeAndLegacyTypesPreserved() throws {
        for value: Any in ["wrong raw type", Data("{}".utf8)] {
            try fixture { defaults, domain, adapter in
                let original = [PreferencesPersistenceAdapter.envelopeKey: value, "hiddenModules": 3]
                defaults.setPersistentDomain(original, forName: domain)
                XCTAssertThrowsError(try PreferencesStore(persistence: adapter).open())
                XCTAssertEqual(defaults.persistentDomain(forName: domain) as NSDictionary?, original as NSDictionary)
            }
        }
    }
    func testAbsentKeysStageWithoutPublishingAndRetryMatchesCleanMigration() throws {
        try fixture { defaults, domain, adapter in
            let m = PreferencesStore(persistence: adapter)
            var phases = [PreferencesPersistenceAdapter.Phase]()
            adapter.fault = { phase in
                phases.append(phase)
                XCTAssertNil(m.live); XCTAssertEqual(m.revision, 0)
                if phase == .afterStage {
                    XCTAssertNotNil(defaults.persistentDomain(forName: domain)?[PreferencesPersistenceAdapter.stageKey])
                    throw PreferencesPersistenceAdapter.Failure.injected
                }
            }
            XCTAssertThrowsError(try m.open())
            XCTAssertNil(defaults.persistentDomain(forName: domain)?[PreferencesPersistenceAdapter.envelopeKey])
            XCTAssertNil(defaults.persistentDomain(forName: domain)?[PreferencesPersistenceAdapter.stageKey])
            XCTAssertEqual(phases, [.beforeStage, .afterStage, .restore])
            adapter.fault = nil; XCTAssertNoThrow(try m.open())
            let retry = try adapter.loadEnvelope()
            try fixture { _, _, clean in
                XCTAssertNoThrow(try PreferencesStore(persistence: clean).open())
                XCTAssertEqual(retry, try clean.loadEnvelope())
            }
        }
    }
}

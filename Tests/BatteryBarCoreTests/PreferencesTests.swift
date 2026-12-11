import Foundation
import XCTest
@testable import BatteryBarCore

final class PreferencesTests: XCTestCase {
    /// Synthetic transaction fixture, deliberately not evidence of native atomicity.
    final class Persistence: PreferencesPersistence {
        enum Failure: Error { case injected }
        var envelope: Data?
        var hidden: [String] = ["CPU", "Battery", "Future", "CPU"]
        var settings: [String: String] = [:]
        var staged: Data?
        var events: [String] = []
        var fail: String?
        var failRestore = false
        func snapshot() -> Data { try! JSONSerialization.data(withJSONObject: ["hidden": hidden, "settings": settings, "envelope": envelope?.base64EncodedString() as Any? ?? NSNull()], options: [.sortedKeys]) }
        func capture() throws -> Data { events.append("capture"); return snapshot() }
        func loadEnvelope() throws -> Data? { envelope }
        func legacyHidden() throws -> [String] { hidden }
        func legacySettings() throws -> [String: String] { settings }
        func stage(_ envelope: Data) throws {
            events.append("stage")
            if fail == "before" { throw Failure.injected }
            staged = envelope
            if fail == "stage" { throw Failure.injected }
        }
        func validateStaged(_ envelope: Data) throws {
            events.append("validate"); XCTAssertEqual(staged, envelope)
            if fail == "validation" { throw Failure.injected }
        }
        func commit(_ envelope: Data) throws {
            events.append("commit"); self.envelope = envelope
            if fail == "commit" { throw Failure.injected }
            staged = nil
        }
        func restore(_ snapshot: Data) throws {
            events.append("restore")
            if failRestore { throw Failure.injected }
            let decoded = try JSONSerialization.jsonObject(with: snapshot) as! [String: Any]
            hidden = decoded["hidden"] as! [String]; settings = decoded["settings"] as! [String: String]
            envelope = (decoded["envelope"] as? String).flatMap { Data(base64Encoded: $0) }; staged = nil
        }
    }
    func testLegacyMigrationPreservesUnknownDuplicatesAndOriginalKeys() throws {
        let p = Persistence()
        let store = PreferencesStore(persistence: p); try store.open()
        XCTAssertEqual(store.live?.visible, ["gpu", "memory", "disk", "network", "sensors"])
        XCTAssertEqual(store.live?.legacyHidden, ["CPU", "Battery", "Future", "CPU"])
        XCTAssertEqual(p.hidden, ["CPU", "Battery", "Future", "CPU"])
        XCTAssertEqual(p.events, ["capture", "stage", "validate", "commit"])
    }
    func testAllHiddenRepairsAllSeven() throws {
        let p = Persistence(); p.hidden = ["CPU", "GPU", "RAM", "Disk", "Network", "Sensors", "Battery", "Future"]
        let store = PreferencesStore(persistence: p); try store.open()
        XCTAssertEqual(store.live?.visible, PreferencesSchema.categories); XCTAssertEqual(store.live?.legacyHidden, p.hidden)
    }
    func testPerFieldDefaultsPreserveValidHiddenChoicesAndSettings() throws {
        let p = Persistence(); p.settings = ["temperature": "fahrenheit", "networkUnit": "invalid", "appearance": "dark", "mode": "invalid", "future": "keep", "cpu.fast": "nan"]
        let store = PreferencesStore(persistence: p); try store.open()
        XCTAssertEqual(store.live?.temperature, "fahrenheit"); XCTAssertEqual(store.live?.networkUnit, "bytes")
        XCTAssertEqual(store.live?.appearance, "dark"); XCTAssertEqual(store.live?.mode, "separate")
        XCTAssertEqual(store.live?.intervals["cpu.fast"], 2); XCTAssertEqual(p.settings["future"], "keep")
        XCTAssertFalse(store.live?.visible.contains("cpu") ?? true)
    }
    func testUnknownSchemaRefusesWithoutWrites() throws {
        let p = Persistence(); var schema = PreferencesSchema(); schema.version = 99; p.envelope = try JSONEncoder().encode(schema)
        let original = p.snapshot(), store = PreferencesStore(persistence: p)
        XCTAssertThrowsError(try store.open()) { XCTAssertEqual($0 as? PreferencesFailure, .unsupportedSchema) }
        XCTAssertEqual(p.snapshot(), original); XCTAssertFalse(p.events.contains("stage")); XCTAssertNil(store.live)
    }
    func testLastVisibleUnknownCategoryAndStaleRevisionRefuseWithoutChanges() throws {
        let p = Persistence(); var schema = PreferencesSchema(); schema.visible = ["cpu"]; p.envelope = try JSONEncoder().encode(schema)
        let store = PreferencesStore(persistence: p); try store.open(); let original = p.snapshot(), live = store.live
        XCTAssertThrowsError(try store.setVisible("cpu", visible: false, expectedRevision: store.revision)) { XCTAssertEqual($0 as? PreferencesFailure, .lastVisible) }
        XCTAssertThrowsError(try store.setVisible("future", visible: true, expectedRevision: store.revision)) { XCTAssertEqual($0 as? PreferencesFailure, .unknownCategory) }
        XCTAssertThrowsError(try store.setVisible("gpu", visible: true, expectedRevision: store.revision + 1)) { XCTAssertEqual($0 as? PreferencesFailure, .staleRevision) }
        XCTAssertEqual(store.live, live); XCTAssertEqual(p.snapshot(), original)
    }
    func testEveryActualTransactionStageRollsBackAndRetryEqualsClean() throws {
        let clean = Persistence()
        let canonical = PreferencesStore(persistence: clean); try canonical.open()
        for phase in ["before", "stage", "validation", "commit"] {
            let p = Persistence(); let original = p.snapshot(); p.fail = phase
            let store = PreferencesStore(persistence: p)
            XCTAssertThrowsError(try store.open(), phase); XCTAssertNil(store.live); XCTAssertEqual(p.snapshot(), original, phase)
            XCTAssertEqual(p.events.last, "restore", phase)
            XCTAssertEqual(p.events.contains("validate"), phase == "validation" || phase == "commit", phase)
            XCTAssertEqual(p.events.contains("commit"), phase == "commit", phase)
            XCTAssertNil(p.staged); p.fail = nil; try store.open()
            XCTAssertEqual(store.live, canonical.live, phase); XCTAssertEqual(p.envelope, clean.envelope, phase)
        }
    }
    func testMutationRollbackKeepsLiveAndRevisionThenRetryAndReopenIdempotent() throws {
        let p = Persistence()
        let m = PreferencesStore(persistence: p); try m.open(); let original = p.snapshot(), live = m.live, revision = m.revision
        p.fail = "commit"
        XCTAssertThrowsError(try m.setVisible("cpu", visible: true, expectedRevision: revision))
        XCTAssertEqual(m.live, live); XCTAssertEqual(m.revision, revision); XCTAssertEqual(p.snapshot(), original)
        p.fail = nil; try m.setVisible("cpu", visible: true, expectedRevision: revision)
        XCTAssertTrue(m.live?.visible.contains("cpu") == true); XCTAssertGreaterThan(m.revision, revision)
        let persisted = p.snapshot(), events = p.events.count, reopened = PreferencesStore(persistence: p); try reopened.open()
        XCTAssertEqual(reopened.live, m.live); XCTAssertEqual(p.snapshot(), persisted)
        XCTAssertFalse(p.events.dropFirst(events).contains("stage"))
    }
    func testRestoreFailureFreezesFurtherWrites() {
        let p = Persistence(); p.fail = "commit"; p.failRestore = true
        let m = PreferencesStore(persistence: p)
        XCTAssertThrowsError(try m.open()) { XCTAssertEqual($0 as? PreferencesFailure, .recoveryRequired) }
        XCTAssertTrue(m.recoveryRequired); let count = p.events.count
        XCTAssertThrowsError(try m.open()); XCTAssertEqual(p.events.count, count); XCTAssertNil(m.live)
    }
    func testSharedCommandsRetainOrdersAndValidateAllFields() throws {
        let p = Persistence()
        let m = PreferencesStore(persistence: p); XCTAssertNoThrow(try m.open())
        let reverse = Array(PreferencesSchema.categories.reversed())
        for command: PreferencesCommand in [.temperature("fahrenheit"), .networkUnit("bits"), .appearance("dark"), .separateOrder(reverse), .combinedOrder(["battery", "cpu"]), .mode("combined"), .interval(.cpuFast, 0.5), .mode("separate")] {
            XCTAssertNoThrow(try m.update(command, expectedRevision: m.revision))
        }
        XCTAssertEqual(m.live?.temperature, "fahrenheit"); XCTAssertEqual(m.live?.networkUnit, "bits")
        XCTAssertEqual(m.live?.appearance, "dark"); XCTAssertEqual(m.live?.separateOrder, reverse)
        XCTAssertEqual(m.live?.combinedOrder, ["battery", "cpu"]); XCTAssertEqual(m.live?.intervals["cpu.fast"], 0.5)
        let bytes = p.snapshot(), revision = m.revision
        for command: PreferencesCommand in [.temperature("bad"), .networkUnit("bad"), .appearance("bad"), .mode("bad"), .interval(.cpuFast, .nan), .interval(.cpuFast, .infinity), .interval(.cpuFast, 0), .interval(.cpuFast, -1), .separateOrder(["cpu"]), .combinedOrder(["cpu", "cpu"]), .combinedOrder(["future"])] {
            XCTAssertThrowsError(try m.update(command, expectedRevision: revision))
            XCTAssertEqual(p.snapshot(), bytes); XCTAssertEqual(m.revision, revision)
        }
        XCTAssertThrowsError(try m.update(.appearance("light"), expectedRevision: revision - 1))
    }
    func testMalformedSchemasNeverDefaultOrOverwrite() throws {
        for payload in [Data("{bad".utf8), Data("{}".utf8)] {
            let p = Persistence(); p.envelope = payload; let original = p.snapshot()
            XCTAssertThrowsError(try PreferencesStore(persistence: p).open()); XCTAssertEqual(p.snapshot(), original)
            XCTAssertFalse(p.events.contains("stage"))
        }
        var schemas = [PreferencesSchema]()
        var a = PreferencesSchema(); a.visible = []; schemas.append(a)
        a = PreferencesSchema(); a.visible = ["future"]; schemas.append(a)
        a = PreferencesSchema(); a.appearance = "bad"; schemas.append(a)
        a = PreferencesSchema(); a.intervals = [:]; schemas.append(a)
        a = PreferencesSchema(); a.combinedOrder = ["cpu", "cpu"]; schemas.append(a)
        for schema in schemas {
            let p = Persistence(); p.envelope = try JSONEncoder().encode(schema); let original = p.snapshot()
            XCTAssertThrowsError(try PreferencesStore(persistence: p).open()); XCTAssertEqual(p.snapshot(), original)
        }
    }
    func testEverySourceLegacyRateUsesIndependentFinitePositiveValidation() throws {
        let p = Persistence(); p.settings = Dictionary(uniqueKeysWithValues: SourceID.allCases.map { ($0.rawValue, "0.25") })
        p.settings["cpu.fast"] = "inf"
        let m = PreferencesStore(persistence: p); try m.open()
        for source in SourceID.allCases {
            XCTAssertEqual(m.live?.intervals[source.rawValue], source.rawValue == "cpu.fast" ? 2 : 0.25)
        }
    }
    func testUnitDefaultsAndLoginPreferenceAreSharedValidatedDataOnly() throws {
        let p = Persistence(); p.settings = ["memoryUnit": "decimal", "capacityUnit": "binary", "loginPreference": "true"]
        let m = PreferencesStore(persistence: p); try m.open()
        XCTAssertEqual(m.live?.memoryUnit, "decimal"); XCTAssertEqual(m.live?.capacityUnit, "binary"); XCTAssertEqual(m.live?.loginPreference, true)
        XCTAssertNoThrow(try m.update(.memoryUnit("binary"), expectedRevision: m.revision))
        XCTAssertNoThrow(try m.update(.capacityUnit("decimal"), expectedRevision: m.revision))
        XCTAssertNoThrow(try m.update(.loginPreference(false), expectedRevision: m.revision))
        XCTAssertEqual(m.live?.memoryUnit, "binary"); XCTAssertEqual(m.live?.capacityUnit, "decimal"); XCTAssertEqual(m.live?.loginPreference, false)
        XCTAssertThrowsError(try m.update(.memoryUnit("bad"), expectedRevision: m.revision))
        XCTAssertThrowsError(try m.update(.capacityUnit("bad"), expectedRevision: m.revision))
    }
    func testChangedValidatedReopenInvalidatesOldRevision() throws {
        let p = Persistence()
        let store = PreferencesStore(persistence: p); try store.open(); let old = store.revision
        var schema = store.live!; schema.appearance = "dark"; p.envelope = try JSONEncoder().encode(schema)
        try store.open(); XCTAssertEqual(store.live, schema); XCTAssertGreaterThan(store.revision, old)
        let bytes = p.snapshot()
        XCTAssertThrowsError(try store.update(.appearance("light"), expectedRevision: old)) { XCTAssertEqual($0 as? PreferencesFailure, .staleRevision) }
        XCTAssertEqual(p.snapshot(), bytes)
        let current = store.revision; try store.open(); XCTAssertEqual(store.revision, current)
        try store.update(.appearance("light"), expectedRevision: current); XCTAssertEqual(store.live?.appearance, "light")
    }
    func testFailedReopenBlocksEvenCurrentRevisionUntilValidatedRetry() throws {
        for payload in [Data("{\"version\":99}".utf8), Data("{bad".utf8)] {
            let p = Persistence()
            let m = PreferencesStore(persistence: p); try m.open(); let saved = m.live!, revision = m.revision
            p.envelope = payload; let bytes = p.snapshot()
            XCTAssertThrowsError(try m.open())
            XCTAssertThrowsError(try m.update(.appearance("dark"), expectedRevision: revision))
            XCTAssertThrowsError(try m.setVisible("cpu", visible: true, expectedRevision: m.revision))
            XCTAssertEqual(p.snapshot(), bytes); XCTAssertEqual(m.live, saved)
            p.envelope = try JSONEncoder().encode(saved); try m.open()
            XCTAssertGreaterThan(m.revision, revision)
            XCTAssertThrowsError(try m.update(.appearance("dark"), expectedRevision: revision))
            try m.update(.appearance("dark"), expectedRevision: m.revision); XCTAssertEqual(m.live?.appearance, "dark")
        }
    }
    func testRestoringGeneralDefaultsChangesOnlyAppearanceAndUnitsInOneTransaction() throws {
        let p = Persistence(); p.hidden = []
        let store = PreferencesStore(persistence: p); try store.open()
        try store.update(.appearance("dark"), expectedRevision: store.revision)
        try store.update(.temperature("fahrenheit"), expectedRevision: store.revision)
        try store.update(.networkUnit("bits"), expectedRevision: store.revision)
        try store.update(.memoryUnit("decimal"), expectedRevision: store.revision)
        try store.update(.capacityUnit("binary"), expectedRevision: store.revision)
        try store.update(.mode("combined"), expectedRevision: store.revision)
        try store.setVisible("gpu", visible: false, expectedRevision: store.revision)
        var expected = try XCTUnwrap(store.live)
        expected.appearance = "system"; expected.temperature = "celsius"; expected.networkUnit = "bytes"
        expected.memoryUnit = "binary"; expected.capacityUnit = "decimal"
        let revision = store.revision
        p.events = []
        try store.update(.restoreGeneralDefaults, expectedRevision: revision)
        XCTAssertEqual(store.live, expected)
        XCTAssertEqual(store.revision, revision + 1)
        XCTAssertEqual(p.events, ["capture", "stage", "validate", "commit"], "One saved change")
        XCTAssertEqual(try JSONDecoder().decode(PreferencesSchema.self, from: XCTUnwrap(p.envelope)), expected)
        XCTAssertThrowsError(try store.update(.restoreGeneralDefaults, expectedRevision: revision), "A stale revision is refused")
    }
}

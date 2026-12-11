import XCTest
import BatteryBarCore

/// Existing Core controls; these are not prospective owner evidence.
final class TopbarTests: XCTestCase {
    private final class Persistence: PreferencesPersistence {
        var bytes: Data?
        init(_ schema: PreferencesSchema) throws { bytes = try JSONEncoder().encode(schema) }
        func capture() throws -> Data { bytes ?? Data() }
        func loadEnvelope() throws -> Data? { bytes }
        func legacyHidden() throws -> [String] { [] }
        func legacySettings() throws -> [String: String] { [:] }
        func stage(_ envelope: Data) throws {}
        func validateStaged(_ envelope: Data) throws {}
        func commit(_ envelope: Data) throws { bytes = envelope }
        func restore(_ snapshot: Data) throws { bytes = snapshot }
    }
    func testC01NondefaultSchemaRoundTripPreservesUnrelatedFields() throws {
        var schema = PreferencesSchema()
        schema.visible = ["cpu", "memory", "battery"]; schema.legacyHidden = ["Future", "RAM"]
        schema.temperature = "fahrenheit"; schema.networkUnit = "bits"; schema.memoryUnit = "decimal"
        schema.capacityUnit = "binary"; schema.loginPreference = true; schema.appearance = "dark"
        schema.mode = "combined"; schema.separateOrder.reverse(); schema.combinedOrder = ["battery", "cpu"]
        let port = try Persistence(schema), store = PreferencesStore(persistence: port)
        try store.open()
        try store.setVisible("memory", visible: false, expectedRevision: store.revision)
        try store.update(.interval(.cpuFast, 0.5), expectedRevision: store.revision)
        try store.update(.interval(.batteryHealth, 913), expectedRevision: store.revision)
        schema.visible = ["cpu", "battery"]; schema.intervals["cpu.fast"] = 0.5; schema.intervals["battery.health"] = 913
        let reopened = PreferencesStore(persistence: port); try reopened.open()
        XCTAssertEqual(store.live, schema); XCTAssertEqual(reopened.live, schema)
        XCTAssertEqual(store.revision, 4)
    }
    func testC02AllSourceCapabilityBoundariesAndFullMapPersistence() throws {
        let port = try Persistence(PreferencesSchema()), store = PreferencesStore(persistence: port)
        try store.open()
        let minima: [SourceID: Double] = [.cpuFast:2, .gpuFast:2, .memoryFast:2, .diskFast:2,
            .networkFast:1, .sensors:5, .processDetail:10, .networkDetail:10,
            .batteryCharge:30, .diskCapacity:30, .batteryHealth:86_400]
        for source in SourceID.allCases {
            let policy = SourceCapability.forSource(source), minimum = minima[source]!
            XCTAssertEqual(policy.minimumInterval, minimum)
            XCTAssertEqual(policy.onDemandOnly, source == .processDetail)
            for requested in [minimum / 2, minimum, minimum * 2] {
                try store.update(.interval(source, requested), expectedRevision: store.revision)
                XCTAssertEqual(store.live?.intervals[source.rawValue], requested)
                XCTAssertEqual(policy.effectiveInterval(requested: requested), max(requested, minimum))
                let reopened = PreferencesStore(persistence: port); try reopened.open()
                XCTAssertEqual(reopened.live, store.live)
                XCTAssertEqual(reopened.live?.intervals.count, SourceID.allCases.count)
            }
            for invalid in [0, -1, Double.nan, .infinity, -.infinity] {
                let bytes = port.bytes, revision = store.revision, live = store.live
                XCTAssertNil(policy.effectiveInterval(requested: invalid))
                XCTAssertThrowsError(try store.update(.interval(source, invalid), expectedRevision: revision))
                XCTAssertEqual(port.bytes, bytes); XCTAssertEqual(store.live, live); XCTAssertEqual(store.revision, revision)
            }
        }
    }
}

extension TopbarTests {
    /// Honest already-supported Store control; does not establish menu wiring.
    func testC03TemperatureRoundTripAndUnrelatedFieldsArePreserved() throws {
        var schema = PreferencesSchema(); schema.networkUnit = "bits"; schema.appearance = "dark"
        let port = try Persistence(schema), store = PreferencesStore(persistence: port)
        try store.open()
        for unit in ["fahrenheit","celsius"] {
            let revision = store.revision
            try store.update(.temperature(unit), expectedRevision: revision)
            schema.temperature = unit
            XCTAssertEqual(store.live, schema); XCTAssertEqual(store.revision, revision + 1)
            let reopened = PreferencesStore(persistence: port); try reopened.open()
            XCTAssertEqual(reopened.live, schema)
        }
    }
}

extension TopbarTests {
    /// Already implemented Store controls, deliberately independent of new UI wiring.
    func testC04NetworkTransactionsPreserveTemperatureAndRejectInvalidOrStaleEdits() throws {
        var schema = PreferencesSchema(); schema.temperature = "fahrenheit"; schema.appearance = "dark"
        let port = try Persistence(schema), store = PreferencesStore(persistence: port); try store.open()
        for unit in ["bits","bytes"] {
            let revision = store.revision
            try store.update(.networkUnit(unit),expectedRevision: revision); schema.networkUnit = unit
            XCTAssertEqual(store.live,schema); XCTAssertEqual(store.revision,revision + 1)
            let reopened = PreferencesStore(persistence: port); try reopened.open(); XCTAssertEqual(reopened.live,schema)
        }
        let bytes = port.bytes, revision = store.revision
        XCTAssertThrowsError(try store.update(.networkUnit("invalid"),expectedRevision: revision))
        XCTAssertThrowsError(try store.update(.networkUnit("bits"),expectedRevision: revision - 1))
        XCTAssertEqual(store.live,schema); XCTAssertEqual(store.revision,revision); XCTAssertEqual(port.bytes,bytes)
    }
}

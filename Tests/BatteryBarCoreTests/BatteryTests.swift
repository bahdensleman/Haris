import XCTest
@testable import BatteryBarCore

/// Battery detail values stay inside real bounds; anything else is rejected rather than shown.
final class BatteryTests: XCTestCase {
    private func detail(adapterWatts: UInt32? = nil, live: Double? = nil) -> BatteryChargeDetail? {
        BatteryChargeDetail(presence: .present, chargePercent: FiniteNumber(80), charging: true,
                            powerSource: .adapter, adapterWatts: adapterWatts, livePowerWatts: live.flatMap(FiniteNumber.init))
    }

    func testTimeEstimatesMustBeRealMacOSEstimates() {
        XCTAssertNotNil(BatteryTimeEstimate(direction: .untilFull, minutes: nil), "Calculating is allowed")
        XCTAssertNotNil(BatteryTimeEstimate(direction: .untilEmpty, minutes: 1))
        XCTAssertNotNil(BatteryTimeEstimate(direction: .untilEmpty, minutes: 6_000))
        XCTAssertNil(BatteryTimeEstimate(direction: .untilEmpty, minutes: 0), "Zero minutes is not an estimate")
        XCTAssertNil(BatteryTimeEstimate(direction: .untilEmpty, minutes: 6_001), "More than 100 hours is not believable")
    }

    func testChargerAndLivePowerOutsideRealBoundsAreRejected() {
        XCTAssertNotNil(detail(adapterWatts: 1)); XCTAssertNotNil(detail(adapterWatts: 1_000))
        XCTAssertNil(detail(adapterWatts: 0), "A 0 W charger is not a reading")
        XCTAssertNil(detail(adapterWatts: 1_001))
        XCTAssertNotNil(detail(live: 0)); XCTAssertNotNil(detail(live: -1_000)); XCTAssertNotNil(detail(live: 1_000))
        XCTAssertNil(detail(live: 1_000.5)); XCTAssertNil(detail(live: -1_000.5))
    }

    func testNoBatteryCarriesNoChargerPowerOrEstimate() {
        let estimate = BatteryTimeEstimate(direction: .untilEmpty, minutes: 30)
        XCTAssertNil(BatteryChargeDetail(presence: .absent, chargePercent: nil, charging: nil, timeRemaining: estimate))
        XCTAssertNil(BatteryChargeDetail(presence: .absent, chargePercent: nil, charging: nil, livePowerWatts: FiniteNumber(5)))
        XCTAssertNotNil(BatteryChargeDetail(presence: .absent, chargePercent: nil, charging: nil, powerSource: .adapter, adapterWatts: 30),
                        "A desktop can still report its power source and charger")
    }

    /// The wire form keeps every battery field and tells "no estimate" from "calculating".
    func testEncodingKeepsEveryBatteryFieldAndCalculatingIsNotMissing() throws {
        func payload(_ detail: BatteryChargeDetail) throws -> [String: Any] {
            let sample = try XCTUnwrap(DetailSample(kind: .batteryCharge, state: .available(.batteryCharge(detail)), capturedAt: 1,
                                                    displayTime: Date(timeIntervalSince1970: 0), completeness: .complete))
            let data = try XCTUnwrap(MonitoringBatchCodec.encode(samples: [], details: [sample]))
            let root = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let rows = try XCTUnwrap(root["details"] as? [[String: Any]])
            return try XCTUnwrap(rows.first?["payload"] as? [String: Any])
        }
        let calculating = try payload(XCTUnwrap(BatteryChargeDetail(presence: .present, chargePercent: FiniteNumber(40), charging: false,
            powerSource: .battery, timeRemaining: BatteryTimeEstimate(direction: .untilEmpty, minutes: nil), livePowerWatts: FiniteNumber(-7.5))))
        XCTAssertEqual(calculating["powerSource"] as? String, "battery")
        let estimate = try XCTUnwrap(calculating["timeRemaining"] as? [String: Any], "Calculating is encoded, not dropped")
        XCTAssertEqual(estimate["direction"] as? String, "untilEmpty")
        XCTAssertTrue(estimate["minutes"] is NSNull)
        XCTAssertEqual(calculating["livePowerWatts"] as? Double, -7.5)
        XCTAssertTrue(calculating["adapterWatts"] is NSNull)

        let none = try payload(XCTUnwrap(BatteryChargeDetail(presence: .present, chargePercent: FiniteNumber(40), charging: nil)))
        for key in ["powerSource", "timeRemaining", "adapterWatts", "livePowerWatts"] {
            XCTAssertTrue(none[key] is NSNull, "\(key) is explicitly empty")
        }
    }

    // MARK: B9 detail fields (data-model.md §1–§2)

    private func charge(presence: BatteryPresence = .present, remaining: UInt32? = nil, full: UInt32? = nil,
                        voltage: UInt32? = nil, current: Int32? = nil, system: UInt32? = nil,
                        adapterVolts: UInt32? = nil, adapterAmps: UInt32? = nil) -> BatteryChargeDetail? {
        BatteryChargeDetail(presence: presence, chargePercent: presence == .absent ? nil : FiniteNumber(72), charging: true,
                            powerSource: .adapter, remainingCapacityMilliampHours: remaining, fullChargeCapacityMilliampHours: full,
                            voltageMillivolts: voltage, currentMilliamps: current, systemPowerMilliwatts: system,
                            adapterVoltageMillivolts: adapterVolts, adapterCurrentMilliamps: adapterAmps)
    }

    private func payload(_ kind: DetailKind, _ value: ModuleDetail) throws -> [String: Any] {
        let sample = try XCTUnwrap(DetailSample(kind: kind, state: .available(value), capturedAt: 1,
                                                displayTime: Date(timeIntervalSince1970: 0), completeness: .complete))
        let data = try XCTUnwrap(MonitoringBatchCodec.encode(samples: [], details: [sample]))
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let rows = try XCTUnwrap(root["details"] as? [[String: Any]])
        return try XCTUnwrap(rows.first?["payload"] as? [String: Any])
    }

    func testNewChargeFieldsKeepTheirValuesAndSign() throws {
        let low = try XCTUnwrap(charge(remaining: 0, full: 1, voltage: 1, current: -100_000, system: 0, adapterVolts: 1, adapterAmps: 1))
        XCTAssertEqual(low.remainingCapacityMilliampHours, 0)
        XCTAssertEqual(low.fullChargeCapacityMilliampHours, 1)
        XCTAssertEqual(low.voltageMillivolts, 1)
        XCTAssertEqual(low.currentMilliamps, -100_000, "Negative current is out of the battery")
        XCTAssertEqual(low.systemPowerMilliwatts, 0)
        XCTAssertEqual(low.adapterVoltageMillivolts, 1)
        XCTAssertEqual(low.adapterCurrentMilliamps, 1)

        let high = try XCTUnwrap(charge(remaining: 1_000_000, full: 1_000_000, voltage: 100_000, current: 100_000,
                                        system: 1_000_000, adapterVolts: 100_000, adapterAmps: 100_000))
        XCTAssertEqual(high.remainingCapacityMilliampHours, 1_000_000)
        XCTAssertEqual(high.fullChargeCapacityMilliampHours, 1_000_000)
        XCTAssertEqual(high.voltageMillivolts, 100_000)
        XCTAssertEqual(high.currentMilliamps, 100_000, "Positive current is into the battery")
        XCTAssertEqual(high.systemPowerMilliwatts, 1_000_000)
        XCTAssertEqual(high.adapterVoltageMillivolts, 100_000)
        XCTAssertEqual(high.adapterCurrentMilliamps, 100_000)

        let typical = try XCTUnwrap(charge(remaining: 3_600, full: 5_000, voltage: 12_650, current: 1_480,
                                           system: 24_500, adapterVolts: 20_000, adapterAmps: 3_000))
        XCTAssertEqual(typical.currentMilliamps, 1_480)
        XCTAssertNil(try XCTUnwrap(charge()).voltageMillivolts, "A missing value stays missing")
    }

    func testNewChargeFieldsOutsideRealBoundsAreRejected() {
        XCTAssertNil(charge(remaining: 1_000_001))
        XCTAssertNil(charge(full: 0), "A zero full charge is not a reading")
        XCTAssertNil(charge(full: 1_000_001))
        XCTAssertNil(charge(voltage: 0))
        XCTAssertNil(charge(voltage: 100_001))
        XCTAssertNil(charge(current: -100_001))
        XCTAssertNil(charge(current: 100_001))
        XCTAssertNil(charge(system: 1_000_001))
        XCTAssertNil(charge(adapterVolts: 0))
        XCTAssertNil(charge(adapterVolts: 100_001))
        XCTAssertNil(charge(adapterAmps: 0))
        XCTAssertNil(charge(adapterAmps: 100_001))
    }

    func testNoBatteryCarriesNoNewBatteryField() {
        XCTAssertNotNil(charge(presence: .absent))
        XCTAssertNil(charge(presence: .absent, remaining: 3_600))
        XCTAssertNil(charge(presence: .absent, full: 5_000))
        XCTAssertNil(charge(presence: .absent, voltage: 12_000))
        XCTAssertNil(charge(presence: .absent, current: 500))
        XCTAssertNil(charge(presence: .absent, system: 20_000))
        XCTAssertNil(charge(presence: .absent, adapterVolts: 20_000))
        XCTAssertNil(charge(presence: .absent, adapterAmps: 3_000))
    }

    func testDesignCapacityAndCapacitySourceFollowTheFigure() throws {
        let apple = try XCTUnwrap(BatteryHealthDetail(presence: .present, cycles: 42, rawCondition: "Normal", rawMaximumCapacity: "98%",
                                                      capacitySource: .macOS, designCapacityMilliampHours: 5_200))
        XCTAssertEqual(apple.capacitySource, .macOS)
        XCTAssertEqual(apple.designCapacityMilliampHours, 5_200)
        let estimate = try XCTUnwrap(BatteryHealthDetail(presence: .present, cycles: nil, rawCondition: nil, rawMaximumCapacity: "96.15%",
                                                         capacitySource: .estimate, designCapacityMilliampHours: 1))
        XCTAssertEqual(estimate.capacitySource, .estimate)
        XCTAssertEqual(estimate.designCapacityMilliampHours, 1)
        XCTAssertNotNil(BatteryHealthDetail(presence: .present, cycles: nil, rawCondition: nil, rawMaximumCapacity: nil,
                                            designCapacityMilliampHours: 1_000_000))
        XCTAssertNotNil(BatteryHealthDetail(presence: .present, cycles: 1, rawCondition: nil, rawMaximumCapacity: nil))

        XCTAssertNil(BatteryHealthDetail(presence: .present, cycles: nil, rawCondition: nil, rawMaximumCapacity: nil,
                                         designCapacityMilliampHours: 0))
        XCTAssertNil(BatteryHealthDetail(presence: .present, cycles: nil, rawCondition: nil, rawMaximumCapacity: nil,
                                         designCapacityMilliampHours: 1_000_001))
        XCTAssertNil(BatteryHealthDetail(presence: .present, cycles: nil, rawCondition: nil, rawMaximumCapacity: "98%"),
                     "A figure always says where it came from")
        XCTAssertNil(BatteryHealthDetail(presence: .present, cycles: nil, rawCondition: nil, rawMaximumCapacity: nil, capacitySource: .macOS),
                     "No figure has no source")
    }

    func testEncodingHasOneKeyPerNewField() throws {
        let chargeKeys = ["remainingCapacityMilliampHours", "fullChargeCapacityMilliampHours", "voltageMillivolts", "currentMilliamps",
                          "systemPowerMilliwatts", "adapterVoltageMillivolts", "adapterCurrentMilliamps"]
        let full = try payload(.batteryCharge, .batteryCharge(XCTUnwrap(charge(remaining: 3_600, full: 5_000, voltage: 12_650, current: -1_480,
                                                                              system: 24_500, adapterVolts: 20_000, adapterAmps: 3_000))))
        XCTAssertEqual(chargeKeys.map { full[$0] as? Int }, [3_600, 5_000, 12_650, -1_480, 24_500, 20_000, 3_000])
        let empty = try payload(.batteryCharge, .batteryCharge(XCTUnwrap(charge())))
        for key in chargeKeys { XCTAssertTrue(empty[key] is NSNull, "\(key) is explicitly empty") }

        let apple = try payload(.batteryHealth, .batteryHealth(XCTUnwrap(BatteryHealthDetail(presence: .present, cycles: 42, rawCondition: nil,
            rawMaximumCapacity: "98%", capacitySource: .macOS, designCapacityMilliampHours: 5_200))))
        XCTAssertEqual(apple["capacitySource"] as? String, "macOS")
        XCTAssertEqual(apple["designCapacityMilliampHours"] as? Int, 5_200)
        let estimate = try payload(.batteryHealth, .batteryHealth(XCTUnwrap(BatteryHealthDetail(presence: .present, cycles: nil, rawCondition: nil,
            rawMaximumCapacity: "96%", capacitySource: .estimate))))
        XCTAssertEqual(estimate["capacitySource"] as? String, "estimate")
        let none = try payload(.batteryHealth, .batteryHealth(XCTUnwrap(BatteryHealthDetail(presence: .present, cycles: nil, rawCondition: nil,
            rawMaximumCapacity: nil))))
        XCTAssertTrue(none["capacitySource"] is NSNull)
        XCTAssertTrue(none["designCapacityMilliampHours"] is NSNull)
    }

    /// The new fields ride on the existing readings; neither one is read more often (FR-020, SC-005).
    func testBatteryReadingIntervalsAreUnchanged() {
        XCTAssertEqual(SourceCapability.forSource(.batteryCharge).minimumInterval, 30)
        XCTAssertEqual(SourceCapability.forSource(.batteryHealth).minimumInterval, 86_400)
    }
}

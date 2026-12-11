import XCTest
import Foundation
@testable import BatteryBar

/// Tiny independent CSV reader: quoted commas, quotes, CR/LF and UTF-8 are decoded,
/// rather than testing the serializer by splitting its output on commas.
enum CSVTestReader {
    enum Invalid: Error { case malformed }
    static let header = "row_kind,timestamp_utc,nominal_interval_seconds,charge_percent,charging,on_charger,cpu_average_percent,memory_average_percent,cpu_temperature_max_c,plug_in_count,resumed,gap_before,raw_capacity_estimate_percent,cycle_count".components(separatedBy: ",")
    static func read(_ data: Data) throws -> [[String]] {
        let bytes = Array(data)
        var rows: [[String]] = [], row: [String] = [], cell: [UInt8] = []
        var quoted = false, closed = false, i = 0
        func finishCell() throws {
            guard let text = String(bytes: cell, encoding: .utf8) else { throw Invalid.malformed }
            row.append(text); cell = []; closed = false
        }
        while i < bytes.count {
            let b = bytes[i]
            if quoted {
                if b == 34 {
                    if i + 1 < bytes.count && bytes[i + 1] == 34 { cell.append(34); i += 1 }
                    else { quoted = false; closed = true }
                } else { cell.append(b) }
            } else if b == 34 {
                guard cell.isEmpty && !closed else { throw Invalid.malformed }
                quoted = true
            } else if b == 44 {
                try finishCell()
            } else if b == 13 {
                guard i + 1 < bytes.count && bytes[i + 1] == 10 else { throw Invalid.malformed }
                try finishCell(); rows.append(row); row = []; i += 1
            } else {
                guard b != 10 && !closed else { throw Invalid.malformed }
                cell.append(b)
            }
            i += 1
        }
        guard !quoted else { throw Invalid.malformed }
        if !cell.isEmpty || !row.isEmpty || closed { try finishCell(); rows.append(row) }
        return rows
    }
    static func records(_ data: Data, file: StaticString = #filePath, line: UInt = #line) throws -> [[String: String]] {
        let rows = try read(data)
        let header = try XCTUnwrap(rows.first, "CSV must contain the contract header", file: file, line: line)
        XCTAssertEqual(header, self.header, "Exact allowlisted header and column order", file: file, line: line)
        return try rows.dropFirst().map { row in
            XCTAssertEqual(row.count, header.count, "Every record has 14 fields", file: file, line: line)
            guard row.count == header.count else { throw Invalid.malformed }
            return Dictionary(uniqueKeysWithValues: zip(header, row))
        }
    }
    static func instant(_ text: String?) -> Date? {
        guard let text else { return nil }
        let parser = ISO8601DateFormatter()
        parser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = parser.date(from: text) { return date }
        parser.formatOptions = [.withInternetDateTime]
        return parser.date(from: text)
    }
}

final class ReportsCSVTests: XCTestCase {
    private let base = ReportsPageTests.base
    private func point(_ offset: Double = 0) -> ReportPoint {
        ReportsPageTests.point(base.addingTimeInterval(offset), charge: 78.125, charging: false, onCharger: true,
                               cpu: 12.3456789012345, memory: 33.3333333333333, temperature: 62.625, plugIns: 2)
    }
    private func snapshot(_ points: [ReportPoint], _ health: [ReportHealth] = [], predecessor: ReportPoint? = nil) -> ReportsCSVSnapshot {
        ReportsCSVSnapshot(points: points, health: health, predecessor: predecessor)
    }
    private func records(_ points: [ReportPoint], _ health: [ReportHealth] = [], predecessor: ReportPoint? = nil) throws -> [[String: String]] {
        try CSVTestReader.records(ReportsCSV.data(snapshot(points, health, predecessor: predecessor)))
    }

    func testCSVHasStableUnitsUTCPrecisionAndCRLFWithoutBOM() throws {
        let p = point(0.125)
        let data = ReportsCSV.data(snapshot([p], [ReportHealth(day: base, capacity: 97.123456789, cycles: 412)]))
        let text = String(decoding: data, as: UTF8.self)
        XCTAssertTrue(text.hasPrefix(CSVTestReader.header.joined(separator: ",") + "\r\n"), "CSV starts with exact header and CRLF, no BOM")
        XCTAssertTrue(text.hasSuffix("\r\n"), "CSV terminates records with CRLF")
        XCTAssertFalse(data.starts(with: [0xEF, 0xBB, 0xBF]), "UTF-8 without BOM")
        let withoutCRLF = text.replacingOccurrences(of: "\r\n", with: "")
        XCTAssertFalse(withoutCRLF.contains("\n") || withoutCRLF.contains("\r"), "No bare record newline")
        let rows = try CSVTestReader.records(data)
        XCTAssertEqual(rows.map { $0["row_kind"] }, ["point", "daily_health"])
        let row = try XCTUnwrap(rows.first)
        XCTAssertEqual(CSVTestReader.instant(row["timestamp_utc"]), p.at, "Preserve fractional timestamp in UTC")
        XCTAssertTrue(row["timestamp_utc"]?.hasSuffix("Z") == true)
        XCTAssertEqual(row["nominal_interval_seconds"], "300")
        for (name, value) in [("charge_percent", p.charge!), ("cpu_average_percent", p.cpu!),
                              ("memory_average_percent", p.memory!), ("cpu_temperature_max_c", p.temperature!)] {
            XCTAssertEqual(row[name].flatMap(Double.init), value, "Recorded precision for \(name), never UI rounding")
        }
        XCTAssertEqual(rows.last?["raw_capacity_estimate_percent"].flatMap(Double.init), 97.123456789)
        XCTAssertEqual(row["raw_capacity_estimate_percent"], "")
        XCTAssertEqual(row["cycle_count"], "")
    }

    func testCSVReaderAndQuotedUnicodeCells() throws {
        // Independent reader sanity check, including embedded CRLF.
        XCTAssertEqual(try CSVTestReader.read(Data("\"a,b\",\"say \"\"hi\"\"\",\"سطر\r\n°C\"\r\n".utf8)), [["a,b", "say \"hi\"", "سطر\r\n°C"]])
        XCTAssertThrowsError(try CSVTestReader.read(Data("\"unclosed".utf8)))
        let cells = ["plain", "", "a,b", "say \"hi\"", "سطر\n°C", "CR\rLF\r\nend"]
        let wire = cells.map(ReportsCSV.escape).joined(separator: ",") + "\r\n"
        XCTAssertEqual(try CSVTestReader.read(Data(wire.utf8)), [cells], "CSV escaping round-trips comma, quote, Unicode and newlines")
        XCTAssertEqual(ReportsCSV.escape("a,b"), "\"a,b\"")
        XCTAssertEqual(ReportsCSV.escape("a\"b"), "\"a\"\"b\"")
    }

    func testCSVIsByteIdenticalAcrossLocalesAndDisplayUnits() throws {
        let s = snapshot([point()])
        let expected = ReportsCSV.data(s, locale: Locale(identifier: "en_US"), temperatureUnit: .celsius)
        XCTAssertFalse(expected.isEmpty, "Locale comparison needs real CSV bytes")
        for locale in ["en_US", "de_DE", "fr_FR", "ar_EG"] {
            for unit in [TemperatureUnit.celsius, .fahrenheit] {
                let actual = ReportsCSV.data(s, locale: Locale(identifier: locale), temperatureUnit: unit)
                XCTAssertEqual(actual, expected, "Fixed CSV units/format for \(locale), \(unit)")
            }
        }
        let row = try XCTUnwrap(CSVTestReader.records(expected).first)
        XCTAssertEqual(row["cpu_temperature_max_c"].flatMap(Double.init), 62.625)
    }

    func testSelectedPeriodBoundsSortingAndIndependentThirtyDayHealth() throws {
        let range = DateInterval(start: base.addingTimeInterval(-3600), end: base)
        let cutoff = base.addingTimeInterval(-30 * 86_400)
        var history = ReportsHistory()
        history.points = [point(1), point(), point(-3600), point(-1), point(-3601)]
        history.health = [ReportHealth(day: base.addingTimeInterval(1), capacity: 1, cycles: 1),
                          ReportHealth(day: base, capacity: 95, cycles: 9),
                          ReportHealth(day: cutoff.addingTimeInterval(-86_400), capacity: 80, cycles: 2),
                          ReportHealth(day: cutoff.addingTimeInterval(-86_400 + 1), capacity: 90, cycles: 3)]
        let s = ReportsCSV.snapshot(history, range: range, now: base)
        XCTAssertEqual(s.points.map(\.at), [base.addingTimeInterval(-1), base], "Points use (start, end] in ascending order")
        XCTAssertEqual(s.predecessor?.at, range.start, "Keep the predecessor outside the selected range")
        XCTAssertEqual(s.health.map(\.cycles), [3, 9], "Health follows the independent 30-day overlap bounds, including end")
        let rows = try CSVTestReader.records(ReportsCSV.data(s))
        XCTAssertEqual(rows.map { $0["row_kind"] }, ["point", "point", "daily_health", "daily_health"])
    }

    func testDailyHealthKeepsStoredLocalDayStartInstantsAcrossDSTAndTimezoneChanges() throws {
        // New York midnight on either side of DST: 05:00Z then 04:00Z.
        let parse = ISO8601DateFormatter()
        let days = [parse.date(from: "2026-03-08T00:00:00-05:00")!, parse.date(from: "2026-03-09T00:00:00-04:00")!]
        let health = days.enumerated().map { ReportHealth(day: $0.element, capacity: Double(99 - $0.offset), cycles: 400 + $0.offset) }
        let now = parse.date(from: "2026-03-10T12:00:00Z")!
        for zone in ["America/New_York", "Asia/Tokyo", "UTC"] {
            var calendar = ReportsPageTests.calendar; calendar.timeZone = TimeZone(identifier: zone)!
            let s = ReportsCSV.snapshot(ReportsHistory(health: health.reversed()),
                range: ReportsModel.range(.today, now: now, calendar: calendar), now: now)
            let rows = try CSVTestReader.records(ReportsCSV.data(s))
            XCTAssertEqual(rows.compactMap { CSVTestReader.instant($0["timestamp_utc"]) }, days, "Stored instants survive calendar change to \(zone)")
            XCTAssertEqual(rows.count, 2, "No invented missing health days")
            for row in rows {
                XCTAssertEqual(row["row_kind"], "daily_health")
                XCTAssertTrue(row["timestamp_utc"]?.hasSuffix("Z") == true)
                for column in CSVTestReader.header[2...11] { XCTAssertEqual(row[column], "", "Daily point-only field \(column) is empty") }
            }
        }
    }

    func testNilZeroFalseAndNonFiniteValuesAreNotConflated() throws {
        let missing = ReportPoint(at: base)
        let zero = ReportPoint(at: base.addingTimeInterval(300), charge: 0, charging: false, onCharger: false,
                               cpu: 0, memory: 0, temperature: 0, plugIns: 0, resumed: false)
        let bad = ReportPoint(at: base.addingTimeInterval(600), charge: .nan, charging: nil, onCharger: nil,
                              cpu: .infinity, memory: -.infinity, temperature: .nan)
        let rows = try records([missing, zero, bad], [ReportHealth(day: base, capacity: nil, cycles: nil),
            ReportHealth(day: base.addingTimeInterval(1), capacity: 0, cycles: 0),
            ReportHealth(day: base.addingTimeInterval(2), capacity: .infinity, cycles: nil)])
        XCTAssertEqual(rows.count, 6)
        guard rows.count == 6 else { return }
        for field in ["charge_percent", "cpu_average_percent", "memory_average_percent", "cpu_temperature_max_c", "plug_in_count"] {
            XCTAssertEqual(rows[0][field], "", "Missing \(field) stays blank")
            XCTAssertEqual(rows[1][field], "0", "Real zero \(field) survives as 0")
            XCTAssertEqual(rows[2][field], "", "Non-finite/unavailable \(field) stays blank")
        }
        for field in ["charging", "on_charger", "resumed"] {
            XCTAssertEqual(rows[0][field], ""); XCTAssertEqual(rows[1][field], "false"); XCTAssertEqual(rows[2][field], "")
        }
        XCTAssertEqual(rows[3]["raw_capacity_estimate_percent"], ""); XCTAssertEqual(rows[3]["cycle_count"], "")
        XCTAssertEqual(rows[4]["raw_capacity_estimate_percent"], "0"); XCTAssertEqual(rows[4]["cycle_count"], "0")
        XCTAssertEqual(rows[5]["raw_capacity_estimate_percent"], "")
    }

    func testGapThresholdResumeAndUnknownPredecessorWithoutFabricatedRows() throws {
        var resumed = point(1200.001); resumed.resumed = true
        var explicitFalse = point(1500.001); explicitFalse.resumed = false
        let rows = try records([point(), point(450), point(900.001), resumed, explicitFalse])
        XCTAssertEqual(rows.count, 5, "Gaps do not fabricate/interpolate samples")
        XCTAssertEqual(rows.map { $0["gap_before"] }, ["", "false", "true", "true", "false"], "450 is continuous; 450.001 and resume break")
        XCTAssertEqual(rows.map { $0["resumed"] }, ["", "", "", "true", "false"])
        let firstResume = try records([resumed])
        XCTAssertEqual(firstResume.first?["gap_before"], "true", "Resume needs no known predecessor")
        let firstFalse = try records([explicitFalse])
        XCTAssertEqual(firstFalse.first?["gap_before"], "", "False resume cannot invent a predecessor")
    }

    func testGapUsesPredecessorOutsideSelectedPeriod() throws {
        for interval in [450.0, 450.001] {
            let predecessor = point(-interval)
            let s = ReportsCSV.snapshot(ReportsHistory(points: [point(), predecessor]),
                range: DateInterval(start: base.addingTimeInterval(-1), end: base), now: base)
            let rows = try CSVTestReader.records(ReportsCSV.data(s))
            XCTAssertEqual(rows.count, 1, "Outside predecessor informs gap but is not exported")
            XCTAssertEqual(rows.first?["gap_before"], interval == 450 ? "false" : "true")
        }
    }

    func testPluggedInNeverSubstitutesForCharging() throws {
        var charging = point(300); charging.charging = true
        var unknown = point(600); unknown.charging = nil
        let rows = try records([point(), charging, unknown])
        XCTAssertEqual(rows.map { $0["on_charger"] }, ["true", "true", "true"])
        XCTAssertEqual(rows.map { $0["charging"] }, ["false", "true", ""])
        XCTAssertEqual(rows.map { $0["plug_in_count"] }, ["2", "2", "2"])
    }

    func testExportUsesRecordedAggregatesAndImmutableSnapshot() throws {
        let f = ReportsPageTests.Fixture(); defer { f.cleanup() }
        f.recorder.start()
        f.read(cpu: 10, used: 2e9, temp: 60, charge: 80, capacity: 97.125, cycles: 400)
        f.read(after: 3600, cpu: 30, used: 6e9, temp: 40, charge: 78, charging: false, adapter: true, capacity: 96.625, cycles: 401,
               refreshHealth: true)
        f.fire()
        // Fixture readiness: these are real recorder outputs, not fabricated aggregates.
        XCTAssertEqual(f.recorder.history.points.count, 1)
        XCTAssertEqual(f.recorder.history.points.first?.cpu, 20)
        XCTAssertEqual(f.recorder.history.points.first?.memory, 25)
        XCTAssertEqual(f.recorder.history.points.first?.temperature, 60)
        XCTAssertEqual(f.recorder.history.points.first?.charge, 78)
        XCTAssertEqual(f.recorder.history.health.first?.capacity, 96.625)
        XCTAssertEqual(f.recorder.history.health.first?.cycles, 401)
        let s = ReportsCSV.snapshot(f.recorder.history,
            range: ReportsModel.range(.today, now: f.date, calendar: ReportsPageTests.calendar), now: f.date)
        let before = ReportsCSV.data(s)
        let rows = try CSVTestReader.records(before)
        let point = try XCTUnwrap(rows.first)
        for (field, value) in [("cpu_average_percent", 20.0), ("memory_average_percent", 25), ("cpu_temperature_max_c", 60), ("charge_percent", 78)] {
            XCTAssertEqual(point[field].flatMap(Double.init), value, "Export recorded aggregate \(field)")
        }
        XCTAssertEqual(point["charging"], "false"); XCTAssertEqual(point["on_charger"], "true")
        XCTAssertEqual(point["plug_in_count"], "1")
        XCTAssertEqual(rows.last?["raw_capacity_estimate_percent"].flatMap(Double.init), 96.625)
        XCTAssertEqual(rows.last?["cycle_count"], "401")
        f.read(after: 3600, cpu: 90, temp: 99, charge: 20, capacity: 92, cycles: 402); f.fire()
        try f.recorder.clear()
        XCTAssertEqual(ReportsCSV.data(s), before, "Later recording and clear cannot mutate requested snapshot")
        XCTAssertEqual(s.points.count, 1); XCTAssertEqual(s.health.count, 1)
    }

    func testCSVContainsOnlyAllowlistedFieldsDespiteUnknownPersistedMetadata() throws {
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(ReportsHistory(points: [point()]))) as? [String: Any])
        let sentinels = ["SYNTHETIC_DEVICE_263", "SYNTHETIC_PROCESS_263", "/synthetic/private/263", "SYNTHETIC_KEY_263"]
        object["deviceName"] = sentinels[0]; object["processName"] = sentinels[1]
        var points = try XCTUnwrap(object["points"] as? [[String: Any]])
        points[0]["path"] = sentinels[2]; points[0]["key"] = sentinels[3]; object["points"] = points
        let data = try JSONSerialization.data(withJSONObject: object)
        let history = try JSONDecoder().decode(ReportsHistory.self, from: data)
        let s = ReportsCSV.snapshot(history, range: DateInterval(start: base.addingTimeInterval(-1), end: base), now: base)
        let output = ReportsCSV.data(s)
        let rows = try CSVTestReader.records(output)
        XCTAssertEqual(rows.count, 1, "Allowlist must still export known data")
        for marker in sentinels { XCTAssertFalse(String(decoding: output, as: UTF8.self).contains(marker)) }
        XCTAssertEqual(Set(rows.first?.keys.map { $0 } ?? []), Set(CSVTestReader.header))
        for row in rows { for cell in row.values { XCTAssertFalse(cell.hasPrefix("="), "No formula cells") } }
    }
}

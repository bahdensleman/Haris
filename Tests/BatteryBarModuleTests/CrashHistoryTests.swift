import XCTest
import AppKit
@testable import BatteryBar

final class CrashReportParserTests:XCTestCase {
    func testIPSTwoFractionDigitsAndNoFractionUseUTC() throws {
        for stamp in ["2026-10-31 12:00:00.00 +0000","2026-10-31 12:00:00 +0000"] {
            let data=try JSONSerialization.data(withJSONObject:["bug_type":"309","app_name":"Sample Notes","timestamp":stamp])
            XCTAssertEqual(CrashReportParser.parse(data,extension:"ips",now:Self.now)?.date,Self.now)
        }
    }

    func testProcessAndDateWithoutExceptionIsNotACrash() {
        XCTAssertNil(CrashReportParser.parse(Data("Process: Sample Notes [123]\n\nDate/Time: 2026-10-31 12:00:00 +0000\n".utf8),extension:"crash",now:Self.now))
    }

    func testIPSFourFractionDigitsAndZLessDatesUseUTC() throws {
        for stamp in ["2026-10-31 12:00:00.0000 +0000","2026-10-31 12:00:00.0000","2026-10-31T12:00:00.0000","2026-10-31 12:00:00"] {
            let data=try JSONSerialization.data(withJSONObject:["bug_type":"309","app_name":"Sample Notes","timestamp":stamp])
            XCTAssertEqual(CrashReportParser.parse(data,extension:"ips",now:Self.now)?.date,Self.now)
        }
    }
    func testLegacyPanicNeedsHeaderEvidenceAndRecordedDate() {
        let header="Date/Time: 2026-10-31 12:00:00.0000 +0000\n\npanic(cpu 0 caller 0x0): synthetic\n"
        XCTAssertEqual(CrashReportParser.parse(Data(header.utf8),extension:"panic",now:Self.now)?.kind,.restart)
        XCTAssertNil(CrashReportParser.parse(Data("Date/Time: 2026-10-31 12:00:00.0000 +0000".utf8),extension:"panic",now:Self.now))
    }

    static let now=Date(timeIntervalSince1970:1793448000)
    static func ips(_ bug:String="309",name:String="Sample Editor",date:Date=now.addingTimeInterval(-60),body:[String:Any]=[:])->Data {
        let header:[String:Any]=["bug_type":bug,"app_name":name,"timestamp":ISO8601DateFormatter().string(from:date),"incident_id":"00000000-0000-0000-0000-000000000001"]
        return try! JSONSerialization.data(withJSONObject:header)+Data([10])+JSONSerialization.data(withJSONObject:body)
    }
    func testModernAppReportUsesRecordedTimeAndName() throws {
        let r=try XCTUnwrap(CrashReportParser.parse(Self.ips(),extension:"ips",now:Self.now))
        XCTAssertEqual(r.name,"Sample Editor");XCTAssertEqual(r.kind,.app);XCTAssertEqual(r.date,Self.now.addingTimeInterval(-60))
    }
    func testPanicNeedsPositiveHeaderTypeAndNeverTreatsAppAsRestart() throws {
        XCTAssertEqual(CrashReportParser.parse(Self.ips("210"),extension:"ips",now:Self.now)?.kind,.restart)
        let r=try XCTUnwrap(CrashReportParser.parse(Self.ips("210",body:["panicString":"panic(cpu 0 caller 0x0): synthetic panic"]),extension:"ips",now:Self.now))
        XCTAssertEqual(r.kind,.restart);XCTAssertEqual(r.name,"Mac restart report")
        XCTAssertEqual(CrashReportParser.parse(Self.ips("309",body:["panicString":"panic(cpu 0)"]),extension:"ips",now:Self.now)?.kind,.app)
    }
    func testUnsupportedMalformedOldFutureMissingDateAndOverCapAreRejected() {
        for data in [Self.ips("298"),Data("broken".utf8),Data("{}\n{}".utf8),Self.ips(date:Self.now.addingTimeInterval(-31*86400)),Self.ips(date:Self.now.addingTimeInterval(61)),Data(repeating:65,count:2*1024*1024+1)] {
            XCTAssertNil(CrashReportParser.parse(data,extension:"ips",now:Self.now))
        }
        XCTAssertNil(CrashReportParser.parse(Self.ips(),extension:"log",now:Self.now))
    }
    func testLegacyReportAndNoFileNameOrMtimeGuess() throws {
        let text="Process: Sample Notes [123]\nDate/Time: 2026-10-31 12:00:00.000 +0000\nIncident Identifier: 00000000-0000-0000-0000-000000000002\nException Type: EXC_BAD_ACCESS\n"
        let r=try XCTUnwrap(CrashReportParser.parse(Data(text.utf8),extension:"crash",now:Self.now))
        XCTAssertEqual(r.name,"Sample Notes");XCTAssertEqual(r.kind,.app)
        XCTAssertNil(CrashReportParser.parse(Data("Process: Notes [1]\nException Type: EXC_BAD_ACCESS".utf8),extension:"crash",now:Self.now))
    }
    func testNamesNeverExposePathsControlsOrRawPanicText() throws {
        for name in ["/Users/synthetic/private.app","unsafe@label","\u{1b}[31mBad\nname"] {
            let r=try XCTUnwrap(CrashReportParser.parse(Self.ips(name:name),extension:"ips",now:Self.now))
            XCTAssertFalse(r.name.contains("/"));XCTAssertFalse(r.name.contains("@"));XCTAssertFalse(r.name.contains("\n"));XCTAssertFalse(r.name.contains("\u{1b}"));XCTAssertLessThanOrEqual(r.name.count,128)
        }
    }
}
final class CrashHistoryControllerTests:XCTestCase {
    func testSleepKeepsCompletedWarningAndOnlyCancelsActiveScan() {
        let f=Fixture();f.owner.attach();defer{f.owner.detach()};f.owner.scan();f.callbacks.last?(f.sample)
        let warning=f.owner.message;f.sleeps.last?();XCTAssertEqual(f.owner.message,warning)
        f.owner.scan();f.sleeps.last?();XCTAssertFalse(f.owner.scanning);XCTAssertEqual(f.cancels,1);XCTAssertTrue(f.owner.message.contains("sleep"))
    }

    final class Fixture {
        var callbacks:[(CrashHistoryScan)->Void]=[],sleeps:[()->Void]=[],cancels=0,stops=0
        lazy var owner=CrashHistoryController(environment:.init(scan:{[unowned self] cb in callbacks.append(cb);return {[weak self] in self?.cancels += 1}},watchSleep:{[unowned self] cb in sleeps.append(cb);return {[weak self] in self?.stops += 1}}))
        var sample:CrashHistoryScan {.init(reports:[.init(id:"synthetic",name:"Sample Editor",date:CrashReportParserTests.now,kind:.app)],readableLocations:1,unavailableLocations:1)}
    }
    func testManualOnlyOneScanAndHonestPartialResults() {
        let f=Fixture();f.owner.attach();XCTAssertTrue(f.callbacks.isEmpty);f.owner.scan();f.owner.scan();XCTAssertEqual(f.callbacks.count,1);XCTAssertTrue(f.owner.scanning)
        f.callbacks.last?(f.sample);XCTAssertFalse(f.owner.scanning);XCTAssertEqual(f.owner.result,f.sample);XCTAssertTrue(f.owner.message.contains("Limited"));f.owner.detach()
    }
    func testCancellationDetachSleepAndStaleResults() throws {
        let f=Fixture();f.owner.attach();f.owner.scan();let old=try XCTUnwrap(f.callbacks.last);f.owner.cancel();XCTAssertEqual(f.cancels,1)
        f.owner.scan();old(f.sample);XCTAssertNil(f.owner.result);XCTAssertTrue(f.owner.scanning);f.sleeps.last?();XCTAssertEqual(f.cancels,2);XCTAssertFalse(f.owner.scanning)
        f.owner.scan();let last=try XCTUnwrap(f.callbacks.last);f.owner.detach();last(f.sample);XCTAssertNil(f.owner.result);XCTAssertEqual(f.stops,1)
    }
    func testUnavailableIsNotZeroAndNoCallbackAfterRelease() {
        let f=Fixture();f.owner.attach();f.owner.scan();f.callbacks.last?(.init(unavailableLocations:2))
        XCTAssertTrue(f.owner.message.contains("unavailable"));f.owner.detach()
    }
}

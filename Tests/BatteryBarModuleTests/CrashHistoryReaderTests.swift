import XCTest
@testable import BatteryBar
final class CrashHistoryReaderTests:XCTestCase {
    func testLegacyReadsChunksAndStopsAtSixtyFourLinesOrByteBound() {
        let header="Process: Sample Notes [123]\nUser ID: 501\n\nDate/Time: 2026-10-31 12:00:00 +0000\nException Type: EXC_BAD_ACCESS\n"
        let f=Files();f.add("legacy.crash",Data((header+String(repeating:"header detail\n",count:1000)).utf8))
        XCTAssertEqual(f.scan().reports.count,1);XCTAssertTrue(f.requested.contains(4096));XCTAssertLessThanOrEqual(f.offsets.values.first ?? Int.max,16384)
        let g=Files();g.add("bounded.crash",Data(("Process: Sample Notes [123]\n"+String(repeating:"x",count:20000)).utf8))
        let result=g.scan();XCTAssertTrue(result.limited);XCTAssertEqual(result.skipped,1);XCTAssertEqual(g.offsets.values.first,16384)
        XCTAssertLessThan(g.requested.count,100)
    }

    func testOtherIPSTypesAndOldLegacyAreIgnoredWithoutLimited() {
        let f=Files();for bug in ["288","298","142","999"] {f.add("type-\(bug).ips",CrashReportParserTests.ips(bug))}
        f.add("crash.ips",CrashReportParserTests.ips())
        f.add("old.crash",Data("Process: Sample Notes [123]\n\nDate/Time: 2026-09-01 12:00:00 +0000\nException Type: EXC_BAD_ACCESS\n".utf8))
        let result=f.scan();XCTAssertEqual(result.reports.count,1);XCTAssertEqual(result.skipped,0);XCTAssertFalse(result.limited)
    }

    func testModernPanicStopsAtJSONHeaderBeforeOversizedBody() {
        let f=Files();let header=Data(CrashReportParserTests.ips("210").prefix(while:{$0 != 10}))
        f.add("modern.panic",header+Data([10])+Data(repeating:65,count:20000))
        let result=f.scan();XCTAssertEqual(result.reports.map(\.kind),[.restart]);XCTAssertEqual(result.skipped,0);XCTAssertFalse(result.limited)
        XCTAssertEqual(f.offsets.values.first,header.count+1)
    }

    func testIgnoredReportTypesDoNotConsumeCandidateLimit() {
        let f=Files();for i in 0..<3 {f.add("ignored-\(i).ips",CrashReportParserTests.ips("298"))}
        var limits=CrashHistoryLimits();limits.candidates=1
        let result=f.scan(limits);XCTAssertTrue(result.reports.isEmpty);XCTAssertEqual(result.skipped,0);XCTAssertFalse(result.limited)
    }

    func testEmptyReportIsMalformedWithoutLimitReached() {
        let f=Files();f.add("empty.ips",Data());let result=f.scan()
        XCTAssertEqual(result.skipped,1);XCTAssertFalse(result.limited);XCTAssertTrue(result.reports.isEmpty)
    }

    func testNewestReportDateWinsBeforeCandidateAndRowCaps() throws {
        let f=Files()
        for i in 0..<1001 {
            let header:[String:Any] = ["bug_type":"309","app_name":"Sample App","timestamp":ISO8601DateFormatter().string(from:CrashReportParserTests.now.addingTimeInterval(Double(i-1001))),"incident_id":String(format:"00000000-0000-0000-0000-%012d",i)]
            f.add("report-\(i).ips",try JSONSerialization.data(withJSONObject:header)+Data([10]))
        }
        let result=f.scan();XCTAssertEqual(result.reports.count,200);XCTAssertTrue(result.limited)
        XCTAssertEqual(result.reports.first?.date,CrashReportParserTests.now.addingTimeInterval(-1))
        XCTAssertEqual(result.reports.last?.date,CrashReportParserTests.now.addingTimeInterval(-200))
    }

    func testReadsOnlyBoundedHeaderAndNeverReportBody() {
        let f=Files();let header=Data(CrashReportParserTests.ips().prefix(while:{$0 != 10}))
        f.add("sample.ips",header+Data("\nPRIVATE BODY MUST NOT BE READ".utf8))
        let result=f.scan();XCTAssertEqual(result.reports.count,1);XCTAssertEqual(f.offsets.values.first,header.count+1)
        XCTAssertTrue(f.requested.allSatisfy {$0 > 0 && $0 <= 16384})
        let g=Files();let legacy="Process: Sample Notes [123]\nUser ID: 501\n\nDate/Time: 2026-10-31 12:00:00.0000 +0000\nException Type: EXC_BAD_ACCESS\n\n"
        g.add("sample.crash",Data((legacy+"BODY").utf8));XCTAssertEqual(g.scan().reports.count,1)
        XCTAssertEqual(g.offsets.values.first,legacy.utf8.count+4)
    }

    final class Files {
        var names:[String]=[], data:[String:Data]=[:], requested:[Int]=[], opened:[String]=[], offsets:[Int32:Int]=[:], byFD:[Int32:String]=[:]
        var time:Double=0
        var operations:CrashHistoryFileOperations { .init(openDirectory:{_ in 1}, entries:{[unowned self] _,cap in (Array(names.prefix(cap)),names.count>cap)}, openFile:{[unowned self] _,name in
            opened.append(name); guard data[name] != nil else{return nil}; let fd=Int32(opened.count+10);byFD[fd]=name;return fd
        }, regularSingleLink:{_ in true}, read:{[unowned self] fd,count in
            requested.append(count);let bytes=data[byFD[fd]!]!, offset=offsets[fd,default:0];let result=Data(bytes.dropFirst(offset).prefix(count));offsets[fd]=offset+result.count;return result
        }, close:{_ in}, clock:{[unowned self] in time}) }
        func scan(_ limits:CrashHistoryLimits = .init())->CrashHistoryScan {
            CrashHistoryReader.scan(roots:[URL(fileURLWithPath:"/fixture/reports")],now:CrashReportParserTests.now,limits:limits,operations:operations)
        }
        func add(_ name:String,_ bytes:Data) {names.append(name);data[name]=bytes}
    }
    func testKnownNonCrashNamesAndTypesAreIgnoredWithoutLimitedWarning() {
        let f=Files(); f.add("JetsamEvent-sample.ips",Data("not read".utf8));f.add("stackshot-sample.ips",Data("not read".utf8))
        f.add("noncrash.ips",CrashReportParserTests.ips("298"));f.add("crash.ips",CrashReportParserTests.ips())
        let result=f.scan();XCTAssertEqual(result.reports.count,1);XCTAssertEqual(result.skipped,0);XCTAssertFalse(result.limited)
        XCTAssertEqual(f.opened,["noncrash.ips","crash.ips"])
    }

    func fixture(_ body:(URL)throws->Void)throws {
        let root=URL(fileURLWithPath:"/private/tmp/haris-e3-test-"+UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:false);defer{try? FileManager.default.removeItem(at:root)};try body(root)
    }
    func testOnlyRecognizedPlainReportsWithDuplicateIDsCountOnce() throws {
        try fixture { root in
            try CrashReportParserTests.ips().write(to:root.appendingPathComponent("one.ips"));try CrashReportParserTests.ips().write(to:root.appendingPathComponent("copy.ips"))
            try Data("unsupported".utf8).write(to:root.appendingPathComponent("other.ips"));try CrashReportParserTests.ips().write(to:root.appendingPathComponent("ignore.txt"))
            let r=CrashHistoryReader.scan(roots:[root,root.appendingPathComponent("missing")],now:CrashReportParserTests.now)
            XCTAssertEqual(r.reports.count,1);XCTAssertEqual(r.readableLocations,1);XCTAssertEqual(r.unavailableLocations,1);XCTAssertGreaterThan(r.skipped,0)
        }
    }
    func testSymlinksDirectoriesAndHardlinksAreNotRead() throws {
        try fixture { root in
            let input=root.appendingPathComponent("input"),outside=root.appendingPathComponent("outside")
            try FileManager.default.createDirectory(at:input,withIntermediateDirectories:false)
            try CrashReportParserTests.ips().write(to:outside)
            let separate=root.appendingPathComponent("separate");try CrashReportParserTests.ips().write(to:separate)
            try FileManager.default.createSymbolicLink(at:input.appendingPathComponent("link.ips"),withDestinationURL:separate)
            try FileManager.default.linkItem(at:outside,to:input.appendingPathComponent("hard.ips"))
            try FileManager.default.createDirectory(at:input.appendingPathComponent("directory.ips"),withIntermediateDirectories:false)
            let r=CrashHistoryReader.scan(roots:[input],now:CrashReportParserTests.now);XCTAssertTrue(r.reports.isEmpty);XCTAssertEqual(r.skipped,3)
            let symlink=root.appendingPathComponent("alias");try FileManager.default.createSymbolicLink(at:symlink,withDestinationURL:input)
            XCTAssertEqual(CrashHistoryReader.scan(roots:[symlink],now:CrashReportParserTests.now).unavailableLocations,1)
        }
    }
    func testFileByteTotalCandidateAndTimeBoundsAreVisible() throws {
        try fixture { root in
            for i in 0..<3{try CrashReportParserTests.ips().write(to:root.appendingPathComponent("\(i).ips"))}
            var l=CrashHistoryLimits();l.fileBytes=10
            XCTAssertTrue(CrashHistoryReader.scan(roots:[root],now:CrashReportParserTests.now,limits:l).limited)
            l = .init();l.candidates=1;XCTAssertTrue(CrashHistoryReader.scan(roots:[root],now:CrashReportParserTests.now,limits:l).limited)
            l = .init();l.totalBytes=10;XCTAssertTrue(CrashHistoryReader.scan(roots:[root],now:CrashReportParserTests.now,limits:l).limited)
            l = .init();l.seconds=0;XCTAssertTrue(CrashHistoryReader.scan(roots:[root],now:CrashReportParserTests.now,limits:l).limited)
        }
    }
    func testCancellationStopsBeforeAnyReadAndEmptyIsDifferentFromDenied() throws {
        try fixture { root in
            let canceled=CrashHistoryReader.scan(roots:[root],now:CrashReportParserTests.now,cancelled:{true});XCTAssertTrue(canceled.limited);XCTAssertEqual(canceled.readableLocations,0)
            let empty=CrashHistoryReader.scan(roots:[root],now:CrashReportParserTests.now);XCTAssertTrue(empty.reports.isEmpty);XCTAssertEqual(empty.readableLocations,1)
            XCTAssertEqual(CrashHistoryReader.scan(roots:[root.appendingPathComponent("denied-or-missing")],now:CrashReportParserTests.now).unavailableLocations,1)
        }
    }
}

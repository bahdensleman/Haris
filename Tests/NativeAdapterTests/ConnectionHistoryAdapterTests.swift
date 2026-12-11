import XCTest
import BatteryBarCore
@testable import BatteryBarPlatform

final class ConnectionHistoryAdapterTests: XCTestCase {
    func testPartialStageWriteFailureRemovesOwnedStageAndKeepsOriginal() {
        let target=URL(fileURLWithPath:"/synthetic/history.json");var files:[URL:Data]=[target:Data("old".utf8)],discarded=0
        let fs=ConnectionHistoryFileSystem(prepare:{_ in},write:{data,url,created in files[url]=Data(data.prefix(1));created();throw ConnectionHistoryAdapter.Failure.unavailable},replace:{_,_ in XCTFail("Failed write must not replace")},discard:{url in discarded += 1;files[url]=nil})
        XCTAssertThrowsError(try fs.replace(Data("new".utf8),at:target));XCTAssertEqual(discarded,1)
        XCTAssertEqual(files,[target:Data("old".utf8)])
    }

    func testFailedExclusiveStageCreationNeverDiscardsAnUnownedEntry() {
        var discarded=0,replaced=0
        let fs=ConnectionHistoryFileSystem(prepare:{_ in},write:{_,_,_ in throw ConnectionHistoryAdapter.Failure.unavailable},replace:{_,_ in replaced += 1},discard:{_ in discarded += 1})
        XCTAssertThrowsError(try fs.replace(Data("new".utf8),at:URL(fileURLWithPath:"/synthetic/history.json")))
        XCTAssertEqual(discarded,0);XCTAssertEqual(replaced,0)
    }

    func testAtomicFileSystemStagesBeforeReplaceAndFailureKeepsOldBytes() throws {
        let destination=URL(fileURLWithPath:"/synthetic/history.json");var bytes:[URL:Data]=[destination:Data("old".utf8)],events:[String]=[],fail=true
        let fs=ConnectionHistoryFileSystem(prepare:{_ in events.append("prepare")},write:{data,url,created in created();XCTAssertNotEqual(url,destination);XCTAssertEqual(url.deletingLastPathComponent(),destination.deletingLastPathComponent());bytes[url]=data;events.append("stage")},replace:{temp,target in events.append("replace");if fail{throw ConnectionHistoryAdapter.Failure.unavailable};bytes[target]=bytes[temp];bytes[temp]=nil},discard:{url in bytes[url]=nil;events.append("discard")})
        XCTAssertThrowsError(try fs.replace(Data("new".utf8),at:destination));XCTAssertEqual(bytes[destination],Data("old".utf8));XCTAssertEqual(bytes.count,1);XCTAssertEqual(events,["prepare","stage","replace","discard"])
        fail=false;try fs.replace(Data("new".utf8),at:destination);XCTAssertEqual(bytes[destination],Data("new".utf8));XCTAssertEqual(bytes.count,1)
    }

    func testTrimWriteFailureStillReturnsHistoryAndDoesNotBlockLaterSave() throws {
        var h=ConnectionHistory();let t=Date(timeIntervalSince1970:100);h.observe(.available,wall:t,monotonic:0);h.end(.stopped,wall:t.addingTimeInterval(1),monotonic:1)
        var object=try XCTUnwrap(JSONSerialization.jsonObject(with:h.encoded()) as? [String:Any]);let first=try XCTUnwrap((object["records"] as? [[String:Any]])?.first)
        // Over-cap file (corruption handling): 1001 closed recent rows need a trimmed rewrite.
        object["records"]=(0..<1001).map { i -> [String:Any] in var row=first;row["id"]=UUID().uuidString;row.removeValue(forKey:"observedDurationSeconds")
            row["startWall"]=t.addingTimeInterval(Double(i)).timeIntervalSinceReferenceDate;row["endWall"]=t.addingTimeInterval(Double(i)+0.5).timeIntervalSinceReferenceDate;return row }
        let f=Fixture();f.data=try JSONSerialization.data(withJSONObject:object);let original=f.data;f.fail=true
        let loaded=try f.adapter.load(now:t.addingTimeInterval(2000));XCTAssertEqual(loaded.records.count,1000);XCTAssertTrue(f.adapter.lastWriteFailed);XCTAssertEqual(f.data,original)
        f.fail=false;XCTAssertNoThrow(try f.adapter.save(loaded));XCTAssertFalse(f.adapter.lastWriteFailed)
    }

    func testExpiryAloneAtLoadNeverRewritesTheFile() throws {
        var h=ConnectionHistory();let t=Date(timeIntervalSince1970:100);h.observe(.available,wall:t,monotonic:0);h.end(.stopped,wall:t.addingTimeInterval(1),monotonic:1)
        let f=Fixture();f.data=try h.encoded();let original=f.data
        let wrong=try f.adapter.load(now:t.addingTimeInterval(40*86400))
        XCTAssertEqual(wrong.records.map(\.id),h.records.map(\.id));XCTAssertTrue(wrong.visible(now:t.addingTimeInterval(40*86400)).isEmpty);XCTAssertEqual(f.writes,0);XCTAssertEqual(f.data,original);XCTAssertFalse(f.adapter.lastWriteFailed)
        XCTAssertEqual(try f.adapter.load(now:t.addingTimeInterval(86400)).records.map(\.id),h.records.map(\.id))
    }

    final class Fixture {
        var data: Data?, maxRead = 0, writes = 0, fail = false
        lazy var adapter = ConnectionHistoryAdapter(storage: .init(read: { [self] maximum in maxRead = maximum; return data }, replace: { [self] value in
            if fail { throw ConnectionHistoryAdapter.Failure.unavailable }; writes += 1; data = value
        }))
    }
    func testAbsentStoreDoesNotWriteAndReadsWithBound() throws {
        let f = Fixture(); let value=try f.adapter.load(now:Date())
        XCTAssertTrue(value.records.isEmpty); XCTAssertEqual(f.maxRead,ConnectionHistory.byteLimit+1); XCTAssertEqual(f.writes,0)
    }
    func testCorruptFutureAndOversizedDataStayUntouchedUntilClear() throws {
        for data in [Data("bad".utf8),Data(#"{"version":2,"records":[],"truncated":false}"#.utf8),Data(repeating:0,count:ConnectionHistory.byteLimit+1)] {
            let f=Fixture();f.data=data
            XCTAssertThrowsError(try f.adapter.load(now:Date()))
            XCTAssertThrowsError(try f.adapter.save(ConnectionHistory()));XCTAssertEqual(f.data,data);XCTAssertEqual(f.writes,0)
            _ = try f.adapter.clear();XCTAssertEqual(f.writes,1)
            XCTAssertTrue(try f.adapter.load(now:Date()).records.isEmpty)
        }
    }
    func testAtomicFailurePreservesOldBytesAndRecoveryClosesUnknownEnd() throws {
        let f=Fixture();var h=ConnectionHistory();let t=Date(timeIntervalSince1970:100)
        h.observe(.unavailable,wall:t,monotonic:0);try f.adapter.save(h)
        let original=f.data;f.fail=true
        XCTAssertThrowsError(try f.adapter.save(ConnectionHistory()));XCTAssertEqual(f.data,original)
        let loaded=try f.adapter.load(now:t)
        XCTAssertEqual(loaded.records.last?.endReason,.unknown);XCTAssertNil(loaded.records.last?.observedDurationSeconds)
        let text=String(data:try loaded.encoded(),encoding:.utf8)!
        for marker in ["SSID","IP","interface","path","application"] { XCTAssertFalse(text.contains(marker)) }
    }
}

import XCTest
@testable import BatteryBar
final class OpenPortsParserTests:XCTestCase {
    func testEmbeddedScopeLoopbackAndMappedRangeWithoutBroadLinkLocalMatch() {
        for host in ["fe80:1::1","fe80::1%lo0","fe80::1","::ffff:127.12.34.56"] {
            let fields=Self.fields.map{$0.hasPrefix("n") ? "n[\(host)]:3000":$0}
            XCTAssertEqual(OpenPortsParser.parse(Self.data(fields),uid:501).records.first?.scope,"This Mac only")
        }
        for host in ["fe80:1::2","fe80::2%lo0","::ffff:192.0.2.1"] {
            let fields=Self.fields.map{$0.hasPrefix("n") ? "n[\(host)]:3000":$0}
            XCTAssertEqual(OpenPortsParser.parse(Self.data(fields),uid:501).records.first?.scope,"Local interface")
        }
    }

    func testMappedLoopbackAndLoopbackZoneAreThisMacOnly() {
        for host in ["::ffff:127.0.0.1","fe80::1%lo0","0:0:0:0:0:ffff:7f00:1"] {
            let fields=Self.fields.map {$0.hasPrefix("n") ? "n[\(host)]:3000":$0}
            XCTAssertEqual(OpenPortsParser.parse(Self.data(fields),uid:501).records.first?.scope,"This Mac only")
        }
        let other=Self.fields.map {$0.hasPrefix("n") ? "n[2001:db8::1]:3000":$0}
        XCTAssertEqual(OpenPortsParser.parse(Self.data(other),uid:501).records.first?.scope,"Local interface")
    }

    static func data(_ fields:[String])->Data{Data((fields.joined(separator:"\0")+"\0\n").utf8)}
    static let fields=["p11","cSampleServer","u501","f4u","tIPv4","PTCP","n127.0.0.1:3000","TST=LISTEN"]
    func testFixedArgumentsAreOwnUserAndNoNameOrNetworkLookups() {
        let args=OpenPortsParser.arguments(uid:501)
        XCTAssertEqual(args,["-n","-P","-l","-b","-w","-M","-a","-u501","-i","-F0pcuftPnT"])
    }
    func testTCPListenerAndUDPBoundPortUseScopeWithoutAddresses() throws {
        let r=OpenPortsParser.parse(Self.data(Self.fields+["f5u","tIPv6","PUDP","n[::]:5353"]),uid:501)
        XCTAssertFalse(r.unavailable);XCTAssertEqual(r.records.count,2)
        XCTAssertEqual(r.records.map(\.port),[3000,5353]);XCTAssertEqual(r.records.map(\.scope),["This Mac only","All interfaces"]);XCTAssertNil(r.records.first?.quitIdentity)
    }
    func testConnectedUDPSocketsAreNotOpenPortsAndDoNotLimitTheSnapshot() {
        let rows=["f5u","tIPv4","PUDP","n*:5353", "f6u","tIPv4","PUDP","n192.0.2.10:61234->203.0.113.4:443",
                  "f7u","tIPv6","PUDP","n[2001:db8::10]:61235->[2001:db8::1]:443", "f8u","tIPv4","PTCP","n127.0.0.1:50000->127.0.0.1:443","TST=ESTABLISHED"]
        let r=OpenPortsParser.parse(Self.data(["p11","cSampleServer","u501"]+rows),uid:501)
        XCTAssertEqual(r.records.count,1);XCTAssertEqual(r.records.first?.port,5353);XCTAssertEqual(r.records.first?.transport,"UDP");XCTAssertEqual(r.records.first?.scope,"All interfaces")
        XCTAssertFalse(r.limited);XCTAssertFalse(r.unavailable)
    }
    func testOtherUsersMissingUIDEstablishedSocketsAndMalformedPortsAreNotOffered() {
        let other=Self.fields.map{$0=="u501" ? "u502":$0}
        XCTAssertTrue(OpenPortsParser.parse(Self.data(other),uid:501).records.isEmpty)
        XCTAssertTrue(OpenPortsParser.parse(Self.data(Self.fields.filter{!$0.hasPrefix("u")}),uid:501).records.isEmpty)
        XCTAssertTrue(OpenPortsParser.parse(Self.data(Self.fields.map{$0=="TST=LISTEN" ? "TST=ESTABLISHED":$0}),uid:501).records.isEmpty)
        for endpoint in ["127.0.0.1:70000","not-a-host:80","127.0.0.1:0"] {
            XCTAssertTrue(OpenPortsParser.parse(Self.data(Self.fields.map{$0.hasPrefix("n") ? "n"+endpoint:$0}),uid:501).records.isEmpty)
        }
    }
    func testPartialMalformedAndOverLimitAreHonestAndNamesSanitized() {
        let valid=Self.data(Self.fields)
        XCTAssertTrue(OpenPortsParser.parse(Data("p11\nu501\nf3\n".utf8),uid:501).limited)
        XCTAssertTrue(OpenPortsParser.parse(Data(repeating:65,count:1024*1024+1),uid:501).limited)
        let r=OpenPortsParser.parse(Self.data(Self.fields.map{$0.hasPrefix("c") ? "c/Users/example/private":$0}),uid:501)
        XCTAssertEqual(r.records.first?.name,"Process")
        XCTAssertEqual(OpenPortsParser.parse(valid+valid,uid:501).records.count,1)
    }
}
final class OpenPortsControllerTests:XCTestCase {
    func testRepeatedSuccessfulConfirmKeepsActualResultAndDoesNotQuitTwice() throws {
        let f=Fixture();f.load();defer{f.owner.detach()};f.owner.reviewQuit(f.row);let id=try XCTUnwrap(f.owner.confirmation).id
        f.owner.confirmQuit(id);let sent=f.owner.message;XCTAssertTrue(sent.contains("Request sent"))
        f.owner.confirmQuit(id);XCTAssertEqual(f.owner.message,sent);XCTAssertEqual(f.quit.requests.count,1)
    }

    func testStaleConfirmationExplainsThatNothingWasQuit() throws {
        let f=Fixture();f.load();defer{f.owner.detach()};f.owner.reviewQuit(f.row);let id=try XCTUnwrap(f.owner.confirmation).id
        f.time=131;f.owner.confirmQuit(id);XCTAssertTrue(f.quit.requests.isEmpty);XCTAssertTrue(f.owner.message.contains("The app changed, nothing was quit"))
        let g=Fixture();g.load();defer{g.owner.detach()};g.owner.reviewQuit(g.row);let old=try XCTUnwrap(g.owner.confirmation).id
        g.quit.apps[0]=QuitAppsControllerTests.app(11,"example.notes",501,20);g.owner.confirmQuit(old)
        XCTAssertTrue(g.quit.requests.isEmpty);XCTAssertTrue(g.owner.message.contains("The app changed, nothing was quit"))
    }

    final class Fixture {
        var time:Double=100,callbacks:[(OpenPortsScan)->Void]=[],sleeps:[()->Void]=[],cancels=0,stops=0
        let quit=QuitAppsControllerTests.Fixture()
        var row:OpenPortRecord {.init(id:"11-4-TCP",pid:11,uid:501,name:"Sample Notes",port:3000,transport:"TCP",scope:"This Mac only",quitIdentity:quit.apps[0].identity)}
        lazy var owner=OpenPortsController(environment:.init(uid:501,now:{[unowned self] in time},scan:{[unowned self] cb in callbacks.append(cb);return {[weak self] in self?.cancels += 1}},watchSleep:{[unowned self] cb in sleeps.append(cb);return {[weak self] in self?.stops += 1}}),quitApps:quit.owner)
        func load(){owner.attach();owner.refresh();callbacks.last?(.init(records:[row]))}
    }
    func testManualOnlyOneSnapshotAndPartialState() {
        let f=Fixture();f.owner.attach();XCTAssertTrue(f.callbacks.isEmpty);f.owner.refresh();f.owner.refresh();XCTAssertEqual(f.callbacks.count,1)
        f.callbacks.last?(.init(records:[f.row],limited:true));XCTAssertEqual(f.owner.result?.records.count,1);XCTAssertTrue(f.owner.message.contains("Limited"));f.owner.detach()
    }
    func testQuitUsesSeparateConfirmationAndE2ProtectedExclusions() throws {
        let f=Fixture();f.load();defer{f.owner.detach()};XCTAssertTrue(f.owner.canQuit(f.row));f.owner.reviewQuit(f.row);let id=try XCTUnwrap(f.owner.confirmation).id
        XCTAssertTrue(f.quit.requests.isEmpty);f.owner.cancelQuit();f.owner.confirmQuit(id);XCTAssertTrue(f.quit.requests.isEmpty)
        f.owner.reviewQuit(f.row);f.owner.confirmQuit(try XCTUnwrap(f.owner.confirmation).id);XCTAssertEqual(f.quit.requests,[f.row.quitIdentity!])
        f.quit.owner.keepOpen(f.quit.apps[0].identity,true);f.owner.reviewQuit(f.row);XCTAssertNil(f.owner.confirmation)
    }
    func testCLIStaleChangedIdentityAndOtherUIDNeverQuit() throws {
        let f=Fixture();f.load();defer{f.owner.detach()};var cli=f.row;cli.quitIdentity=nil;XCTAssertFalse(f.owner.canQuit(cli));f.owner.reviewQuit(cli);XCTAssertNil(f.owner.confirmation)
        f.owner.reviewQuit(f.row);let id=try XCTUnwrap(f.owner.confirmation).id;f.time=131;f.owner.confirmQuit(id);XCTAssertTrue(f.quit.requests.isEmpty);XCTAssertFalse(f.owner.canQuit(f.row))
        let g=Fixture();g.load();g.owner.reviewQuit(g.row);let old=try XCTUnwrap(g.owner.confirmation).id;g.quit.apps[0]=QuitAppsControllerTests.app(11,"example.notes",501,20);g.owner.confirmQuit(old);XCTAssertTrue(g.quit.requests.isEmpty);g.owner.detach()
        let h=Fixture();h.owner.attach();h.owner.refresh();var wrong=h.row;wrong.quitIdentity=QuitAppsControllerTests.app(11,"example.notes",502).identity;h.callbacks.last?(.init(records:[wrong]));XCTAssertFalse(h.owner.canQuit(wrong));h.owner.detach()
    }
    func testSleepDetachAndStaleCallbacksCancelAndClear() throws {
        let f=Fixture();f.owner.attach();f.owner.refresh();let old=try XCTUnwrap(f.callbacks.last);f.owner.cancel();old(.init());f.owner.refresh();old(.init(records:[f.row]));XCTAssertNil(f.owner.result);XCTAssertTrue(f.owner.scanning)
        f.callbacks.last?(.init());f.owner.refresh();f.sleeps.last?();XCTAssertFalse(f.owner.scanning);f.owner.detach();XCTAssertEqual(f.stops,1)
    }
    func testCancellationWaitsForOwnedReaderCleanupBeforeRestartOrIdle() throws {
        let f=Fixture();f.owner.attach();f.owner.refresh();let old=try XCTUnwrap(f.callbacks.last)
        f.owner.cancel();var idle=0;f.owner.whenIdle{idle += 1};f.owner.refresh()
        XCTAssertEqual(f.callbacks.count,1);XCTAssertEqual(idle,0)
        old(.init(records:[f.row]));XCTAssertEqual(idle,1);XCTAssertNil(f.owner.result)
        f.owner.refresh();XCTAssertEqual(f.callbacks.count,2);old(.init(records:[f.row]))
        XCTAssertTrue(f.owner.scanning);XCTAssertNil(f.owner.result)
        f.callbacks.last?(.init());f.owner.whenIdle{idle += 1};XCTAssertEqual(idle,2);f.owner.detach()
    }
    func testFailedSnapshotIsNotEmptySuccess() {
        let f=Fixture();f.owner.attach();f.owner.refresh();f.callbacks.last?(.init(unavailable:true));XCTAssertTrue(f.owner.message.contains("unavailable"));f.owner.detach()
    }
}

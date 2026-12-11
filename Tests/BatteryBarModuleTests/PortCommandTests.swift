import XCTest
@testable import BatteryBar
final class PortCommandTests:XCTestCase {
    func testMissingLaunchIdentityStillTerminatesAndKillsOwnedRunningChildAtDeadline() {
        let f=Fixture();f.running=true;f.stayRunning=true;var signals:[Int32]=[]
        let owned=PortOwnedSignal(expected:nil,identity:{_ in nil},send:{pid,signal in XCTAssertEqual(pid,42);signals.append(signal);if signal == 9 {f.running=false}},ownedPID:42,isRunning:{f.running})
        var operations=f.ops;operations.terminate={owned.signal(15)};operations.kill={owned.signal(9)}
        let result=PortCommand.run(uid:501,cancelled:{false},operations:operations)
        XCTAssertNil(result.data);XCTAssertEqual(signals,[15,9]);XCTAssertFalse(f.running);XCTAssertEqual(f.waits,1)
        owned.signal(9);XCTAssertEqual(signals,[15,9])
    }

    func testKillRevalidatesChildStartTimeAtTheSignalBoundary() {
        let initial=PortChildIdentity(pid:42,seconds:10,microseconds:1)
        var current:PortChildIdentity?=initial, signals:[Int32]=[]
        let owned=PortOwnedSignal(expected:initial,identity:{_ in current},send:{_,signal in signals.append(signal)})
        let f=Fixture();f.running=true;f.stayRunning=true;var operations=f.ops
        operations.terminate={ current = .init(pid:42,seconds:11,microseconds:1) }
        operations.kill={ owned.signal(9);f.running=false }
        var calls=0;_ = PortCommand.run(uid:501,cancelled:{calls += 1;return calls>1},operations:operations)
        XCTAssertTrue(signals.isEmpty);XCTAssertEqual(f.waits,1)
        current=initial;owned.signal(9);XCTAssertEqual(signals,[9])
        current=nil;owned.signal(9);XCTAssertEqual(signals,[9])
    }

    func testStderrNoiseAndEmptyExitOneAreCleanWhileBadStdoutIsLimited() {
        let f=Fixture();f.errors=[.bytes(Data(repeating:65,count:8192)),.end]
        let good=PortCommand.run(uid:501,cancelled:{false},operations:f.ops);XCTAssertNotNil(good.data);XCTAssertFalse(good.limited)
        let g=Fixture();g.output=[.end];g.exit=1;g.errors=[.bytes(Data("warning".utf8)),.end]
        let empty=PortCommand.run(uid:501,cancelled:{false},operations:g.ops);XCTAssertEqual(empty.data,Data());XCTAssertFalse(empty.limited)
        for bytes in [Data([255]),Data(repeating:65,count:1024*1024+1)] {
            let h=Fixture();h.output=[.bytes(bytes),.end]
            let result=PortCommand.run(uid:501,cancelled:{false},operations:h.ops);XCTAssertNotNil(result.data);XCTAssertTrue(result.limited)
        }
    }

    final class Fixture {
        var output:[PortCommandRead]=[.bytes(OpenPortsParserTests.data(OpenPortsParserTests.fields)),.end]
        var errors:[PortCommandRead]=[.end]
        var running=false,launchOK=true,exit:Int32?=0,time:Double=0
        var launches:[(String,[String])]=[],terminated=0,killed=0,waits=0,closes=0,stayRunning=false
        var ops:PortCommandOperations{.init(launch:{[unowned self] p,a in launches.append((p,a));return launchOK},readOutput:{[unowned self] in output.isEmpty ? .end:output.removeFirst()},readError:{[unowned self] in errors.isEmpty ? .end:errors.removeFirst()},running:{[unowned self] in running},exitStatus:{[unowned self] in exit},now:{[unowned self] in time += 0.02;return time},pause:{},terminate:{[unowned self] in terminated += 1;if !stayRunning{running=false}},kill:{[unowned self] in killed += 1;running=false},wait:{[unowned self] in waits += 1},close:{[unowned self] in closes += 1})}
    }
    func testOnlyFixedLsofCommandDrainsAndReaps() {
        let f=Fixture();let r=PortCommand.run(uid:501,cancelled:{false},operations:f.ops)
        XCTAssertEqual(r.data,OpenPortsParserTests.data(OpenPortsParserTests.fields));XCTAssertEqual(f.launches.first?.0,"/usr/sbin/lsof");XCTAssertEqual(f.launches.first?.1,["-n","-P","-l","-b","-w","-M","-a","-u501","-i","-F0pcuftPnT"]);XCTAssertEqual(f.waits,1);XCTAssertEqual(f.closes,1);XCTAssertEqual(f.terminated,0)
    }
    func testCancellationBeforeLaunchAndWhileRunningReapsOnlyOwnedChild() {
        let f=Fixture();let r=PortCommand.run(uid:501,cancelled:{true},operations:f.ops);XCTAssertTrue(r.cancelled);XCTAssertTrue(f.launches.isEmpty);XCTAssertEqual(f.waits,0)
        let g=Fixture();g.running=true;g.stayRunning=true;var reads=0
        let cancelled=PortCommand.run(uid:501,cancelled:{reads += 1;return reads>1},operations:g.ops)
        XCTAssertTrue(cancelled.cancelled);XCTAssertEqual(g.terminated,1);XCTAssertEqual(g.killed,1);XCTAssertEqual(g.waits,1);XCTAssertEqual(g.closes,1)
    }
    func testTimeoutIsUnavailableAndOversizeStdoutLimitedWhileStderrIsIgnored() {
        let f=Fixture();f.running=true;let r=PortCommand.run(uid:501,cancelled:{false},operations:f.ops);XCTAssertNil(r.data);XCTAssertEqual(f.terminated,1);XCTAssertEqual(f.waits,1)
        for error in [false,true] {
            let g=Fixture();if error{g.errors=[.bytes(Data(repeating:65,count:4097))]}else{g.output=[.bytes(Data(repeating:65,count:1024*1024+1))]}
            let result=PortCommand.run(uid:501,cancelled:{false},operations:g.ops);XCTAssertNotNil(result.data);XCTAssertEqual(result.limited,!error);XCTAssertEqual(g.waits,1);XCTAssertEqual(g.closes,1)
        }
    }
    func testNonzeroExitLaunchFailureReadFailureAndWarningAreDistinct() {
        let f=Fixture();f.exit=2;XCTAssertNil(PortCommand.run(uid:501,cancelled:{false},operations:f.ops).data)
        let g=Fixture();g.launchOK=false;XCTAssertNil(PortCommand.run(uid:501,cancelled:{false},operations:g.ops).data);XCTAssertEqual(g.waits,0);XCTAssertEqual(g.closes,1)
        let h=Fixture();h.output=[.failed];XCTAssertNil(PortCommand.run(uid:501,cancelled:{false},operations:h.ops).data);XCTAssertEqual(h.waits,1)
        let i=Fixture();i.errors=[.bytes(Data("diagnostic".utf8)),.end];XCTAssertFalse(PortCommand.run(uid:501,cancelled:{false},operations:i.ops).limited)
        let j=Fixture();j.output=[.end];j.exit=1;XCTAssertEqual(PortCommand.run(uid:501,cancelled:{false},operations:j.ops).data,Data())
    }
}

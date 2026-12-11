import XCTest
import Darwin
import BatteryBarCore
@testable import BatteryBarPlatform

final class NetworkSpeedAdapterTests: XCTestCase {
    final class Fixture {
        var now = 0.0, cancelled = false, launched = true, exit: Int32? = 0
        var events: [String] = [], args: [String] = [], path = "", reads: [NetworkSpeedRead] = [.data(Data(#"{"dl_throughput":2000000,"ul_throughput":1000000}"#.utf8)), .eof]
        lazy var process = NetworkSpeedProcess(start: { [self] path, args in self.path = path; self.args = args; events.append("start"); return launched },
            read: { [self] in reads.isEmpty ? .idle : reads.removeFirst() }, reap: { [self] in if exit != nil { events.append("reaped") }; return exit },
            terminate: { [self] in events.append("terminate") }, kill: { [self] in events.append("kill"); exit = 137 },
            close: { [self] in events.append("close") }, pause: { [self] in now += 1 }, clock: { [self] in now })
        func run() -> NetworkSpeedOutcome { NetworkSpeedAdapter.run(process: process, cancelled: { self.cancelled }, stopping: { self.events.append("stopping") }) }
    }
    func testFixedArgumentsAndSuccessfulResultAfterReapingAndClose() throws {
        let f = Fixture(); let result = try XCTUnwrap(f.run().result)
        XCTAssertEqual(f.path, "/usr/bin/networkQuality"); XCTAssertEqual(f.args, ["-c", "-M", "60"])
        XCTAssertEqual(result.downloadMbps, 2); XCTAssertEqual(f.events.last, "close"); XCTAssertTrue(f.events.contains("reaped"))
        XCTAssertFalse(f.events.contains("terminate"))
    }
    func testDeadlineTerminatesThenEscalatesAndReapsBeforeClose() {
        let f = Fixture(); f.exit = nil; f.reads = [.eof]
        XCTAssertEqual(f.run().failure, .timeout)
        XCTAssertGreaterThanOrEqual(f.now, 80)
        XCTAssertEqual(f.events, ["start", "stopping", "terminate", "kill", "reaped", "close"])
    }
    func testCancellationAfterLaunchAndOutputCapKeepOwnershipUntilReap() {
        let f = Fixture(); f.exit = nil
        f.process.read = { f.cancelled = true; return .idle }
        XCTAssertEqual(f.run().failure, .cancelled)
        XCTAssertEqual(f.events.filter { $0 == "terminate" }.count, 1); XCTAssertEqual(f.events.last, "close")
        let g = Fixture(); g.exit = nil; g.reads = [.data(Data(repeating: 0, count: (1 << 20) + 1))]
        XCTAssertEqual(g.run().failure, .outputLimit); XCTAssertTrue(g.events.contains("kill")); XCTAssertEqual(g.events.last, "close")
    }
    func testCancelledBeforeStartAndDeniedLaunchNeverSignal() {
        let f = Fixture(); f.cancelled = true
        XCTAssertEqual(f.run().failure, .cancelled); XCTAssertFalse(f.events.contains("start"))
        let g = Fixture(); g.launched = false
        XCTAssertEqual(g.run().failure, .unavailable); XCTAssertFalse(g.events.contains("terminate"))
        XCTAssertEqual(g.events.last, "close")
    }
    func testNonzeroExitAndMalformedOutputAreUnavailable() {
        let f = Fixture(); f.exit = 1; XCTAssertNil(f.run().result)
        let g = Fixture(); g.reads = [.data(Data("bad".utf8)), .eof]; XCTAssertNil(g.run().result)
    }
}

final class NetworkSpeedChildTests: XCTestCase {
    func testMultiChunkStderrFloodBeforeStdoutIsDiscardedAndSucceeds() {
        let f=Fixture();f.errors=Array(repeating:.data(Data(repeating:65,count:4096)),count:20)+[.eof]
        f.output=Array(repeating:.idle,count:20)+[.data(Data(#"{"dl_throughput":2000000,"ul_throughput":1000000}"#.utf8)),.eof]
        let result=f.run();XCTAssertEqual(result.result?.downloadMbps,2);XCTAssertNil(result.failure)
        XCTAssertTrue(f.errors.isEmpty);XCTAssertTrue(f.signals.isEmpty)
    }

    func testStderrKeepsDrainingAfterStdoutEOFUntilChildExits() {
        let f=Fixture();f.exitAfterErrorsDrained=true
        f.errors=Array(repeating:.data(Data(repeating:66,count:4096)),count:80)+[.eof] // more than read() can drain before stdout EOF
        let result=f.run();XCTAssertEqual(result.result?.downloadMbps,2);XCTAssertNil(result.failure)
        XCTAssertTrue(f.errors.isEmpty);XCTAssertTrue(f.signals.isEmpty);XCTAssertLessThan(f.time,75)
    }

    func testInjectedLiveOwnerArgumentsTimeoutCancelAndOutputCap() {
        let normal=Fixture();_=normal.run();XCTAssertEqual(normal.args,["-c","-M","60"])
        let timeout=Fixture();timeout.exit=nil;timeout.output=[.eof]
        XCTAssertEqual(timeout.run().failure,.timeout);XCTAssertEqual(timeout.signals,[SIGTERM,SIGKILL]);XCTAssertEqual(Set(timeout.closed),Set([2,3,4,5]))
        let cancel=Fixture();cancel.exit=nil;XCTAssertEqual(cancel.run(cancelled:{cancel.pipeCount>0}).failure,.cancelled);XCTAssertEqual(cancel.signals,[SIGTERM,SIGKILL])
        let cap=Fixture();cap.exit=nil;cap.output=[.data(Data(repeating:0,count:(1<<20)+1))]
        XCTAssertEqual(cap.run().failure,.outputLimit);XCTAssertEqual(cap.signals,[SIGTERM,SIGKILL])
    }

    func testSpawnResetsMaskAndSignalDispositions() {
        let f=Fixture();_=f.run()
        XCTAssertNotEqual(f.flags & Int16(POSIX_SPAWN_SETSIGMASK),0);XCTAssertNotEqual(f.flags & Int16(POSIX_SPAWN_SETSIGDEF),0)
        XCTAssertTrue(f.mask.isEmpty);XCTAssertEqual(Set(f.defaults),Set([SIGTERM,SIGINT,SIGPIPE]))
    }

    final class Fixture {
        var pipeCount:Int32 = 0, time = 0.0, flags:Int16 = 0, defaults:[Int32] = [], mask:[Int32] = [], args:[String] = [], signals:[Int32] = [], closed:[Int32] = [], exit:Int32? = 0, exitAfterErrorsDrained = false
        var output:[NetworkSpeedRead] = [.data(Data(#"{"dl_throughput":2000000,"ul_throughput":1000000}"#.utf8)),.eof]
        var errors:[NetworkSpeedRead] = [.data(Data("synthetic warning".utf8)),.eof]
        lazy var operations = NetworkSpeedChildOperations(pipe:{[unowned self] in pipeCount += 2;return(pipeCount,pipeCount+1)},configure:{_ in true},spawn:{[unowned self] path,args,out,err,flags,mask,defaults in
            XCTAssertEqual(path,"/usr/bin/networkQuality");XCTAssertNotEqual(out,err);self.args=args;self.flags=flags;self.mask=mask;self.defaults=defaults;return 42
        },read:{[unowned self] fd in if fd == 2 { return output.isEmpty ? .eof:output.removeFirst() }; return errors.isEmpty ? .eof:errors.removeFirst()},reap:{[unowned self] _ in exitAfterErrorsDrained && !errors.isEmpty && !signals.contains(SIGKILL) ? nil : exit},signal:{[unowned self] _,signal in signals.append(signal);if signal == SIGKILL {exit=137}},close:{[unowned self] in closed.append($0)})
        func run(cancelled:@escaping()->Bool = {false})->NetworkSpeedOutcome {
            let child = OwnedNetworkQualityChild(operations:operations)
            let p = NetworkSpeedProcess(start:child.start,read:child.read,reap:child.reap,terminate:{child.signal(SIGTERM)},kill:{child.signal(SIGKILL)},close:child.close,pause:{self.time += 1},clock:{self.time})
            return NetworkSpeedAdapter.run(process:p,cancelled:cancelled,stopping:{})
        }
    }
    func testSeparateStderrWarningDoesNotCorruptStdoutJSON() {
        let f=Fixture();let result=f.run();XCTAssertEqual(result.result?.downloadMbps,2);XCTAssertNil(result.failure)
        XCTAssertEqual(Set(f.closed),Set([2,3,4,5]));XCTAssertEqual(f.pipeCount,4)
    }
}

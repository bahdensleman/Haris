// Test harness for Sources/BatteryBar/Shell.swift (not part of the app target).
// Run all nine checks with `swift test`, or build the standalone harness:
//   swiftc -parse-as-library -o .build/shell-harness scripts/shell-harness.swift Sources/BatteryBar/Shell.swift && .build/shell-harness
import Foundation
import Darwin

#if BATTERYBAR_SWIFT_TESTS
import XCTest
@testable import BatteryBar
#endif
struct ShellHarness {
    /// Open pipe/FIFO fds in this process.
    static func pipeFDs() -> [Int32] {
        (0..<Int32(1024)).filter { fd in
            var st = stat()
            return fstat(fd, &st) == 0 && (st.st_mode & S_IFMT) == S_IFIFO
        }
    }

    /// pgrep -f, without going through Shell.
    static func running(_ pattern: String) -> [String] {
        autoreleasepool {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
            p.arguments = ["-lf", pattern]
            let out = Pipe()
            p.standardOutput = out
            guard (try? p.run()) != nil else { return [] }
            let data = out.fileHandleForReading.readDataToEndOfFile()
            try? out.fileHandleForReading.close()
            p.waitUntilExit()
            return String(decoding: data, as: UTF8.self).split(separator: "\n").map(String.init)
                .filter { !$0.contains("pgrep") }
        }
    }

    static func check(_ name: String, _ path: String, _ args: [String], timeout: TimeInterval,
                      expectNil: Bool?, maxSeconds: Double, leftover: String? = nil, leftoverExpected: Bool = false,
                      environment: [String: String] = ProcessInfo.processInfo.environment, report: Bool = true) -> Bool {
        let fdsBefore = pipeFDs()
        let start = DispatchTime.now().uptimeNanoseconds
        let result = autoreleasepool { Shell.run(path, args, timeout: timeout) }
        let secs = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9
        usleep(100_000)   // let killed processes disappear from the process table
        let fdsAfter = pipeFDs()
        let left = leftover.map(running) ?? []

        let ok = passes(secs: secs, maxSeconds: maxSeconds, slack: timingSlack(environment), sameFDs: fdsAfter == fdsBefore,
                        resultIsNil: result == nil, expectNil: expectNil, leftover: !left.isEmpty,
                        leftoverExpected: leftoverExpected)

        let res = result.map { "\($0.count) bytes \(String(decoding: $0.prefix(16), as: UTF8.self).debugDescription)" } ?? "nil"
        guard report else { return ok }
        print(String(format: "%@ %-34@ -> %-22@ %.2fs  pipe fds %d->%d  leftover: %@",
                     ok ? "PASS" : "FAIL", name, res, secs, fdsBefore.count, fdsAfter.count,
                     left.isEmpty ? "none" : left.joined(separator: ", ") + (leftoverExpected ? " (orphan, expected)" : "")))
        return ok
    }

    static func echo() -> Bool {
        check("echo hi", "/bin/echo", ["hi"], timeout: 5, expectNil: false, maxSeconds: 1)
    }

    static func nonzeroExit() -> Bool {
        check("false", "/usr/bin/false", [], timeout: 5, expectNil: true, maxSeconds: 1)
    }

    static func sleepTimeout() -> Bool {
        check("sleep 5, timeout 0.2", "/bin/sleep", ["5"], timeout: 0.2, expectNil: true, maxSeconds: 0.35,
              leftover: "^/bin/sleep 5$")
    }

    static func closedOutputExecTimeout() -> Bool {
        check("exec 1>&-; sleep 60 (t 0.2)", "/bin/sh", ["-c", "exec 1>&-; exec /bin/sleep 61"], timeout: 0.2,
              expectNil: true, maxSeconds: 0.35, leftover: "sleep 61")
    }

    static func closedOutputChildTimeout() -> Bool {
        check("sh: close stdout; sleep (t 0.2)", "/bin/sh", ["-c", "exec 1>&-; /bin/sleep 62"], timeout: 0.2,
              expectNil: true, maxSeconds: 0.35, leftover: "sleep 62", leftoverExpected: true)
    }

    static func inheritedOutputTimeout() -> Bool {
        check("sleep 60 & exit 0 (t 0.2)", "/bin/sh", ["-c", "/bin/sleep 63 & exit 0"], timeout: 0.2,
              expectNil: nil, maxSeconds: 0.35, leftover: "sleep 63", leftoverExpected: true)
    }

    static func outputLimit() -> Bool {
        check("yes (> 1 MiB cap)", "/usr/bin/yes", [], timeout: 5, expectNil: true, maxSeconds: 1,
              leftover: "^/usr/bin/yes$")
    }

    static func missingExecutable() -> Bool {
        check("missing executable", "/nonexistent/tool", [], timeout: 1, expectNil: true, maxSeconds: 0.1)
    }

    /// The longest the real ps run may take. Shell.run's timeout below still ends a hang.
    /// Extra seconds on every time limit, for slow shared machines such as GitHub's runners (#584).
    static let maxTimingSlack: Double = 1
    static func timingSlack(_ environment: [String: String] = ProcessInfo.processInfo.environment) -> Double {
        guard let text = environment["HARIS_TIMING_SLACK"], let value = Double(text), value.isFinite, value > 0 else {
            return 0
        }
        return min(value, maxTimingSlack)
    }

    /// One check's verdict, kept apart from running it so the slack can be tested (#584).
    static func passes(secs: Double, maxSeconds: Double, slack: Double, sameFDs: Bool, resultIsNil: Bool,
                       expectNil: Bool?, leftover: Bool, leftoverExpected: Bool) -> Bool {
        var ok = secs <= maxSeconds + slack && sameFDs
        if let expectNil { ok = ok && (resultIsNil == expectNil) }
        if !leftoverExpected { ok = ok && !leftover }
        return ok
    }

    static let processListingLimit: Double = 5
    static let processListingTimeout: TimeInterval = 10
    static func processListing() -> Bool {
        check("ps (real use)", "/bin/ps", ["-Aceo", "pcpu,comm", "-r"], timeout: processListingTimeout, expectNil: false,
              maxSeconds: processListingLimit)
    }

    static func cleanup() {
        // Clean up the expected orphans so they don't linger for a minute.
        for pattern in ["sleep 62", "sleep 63"] {
            let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/pkill"); p.arguments = ["-f", pattern]
            try? p.run(); p.waitUntilExit()
        }
    }

#if !BATTERYBAR_SWIFT_TESTS
    static func main() {
        let results = [
            echo(),
            nonzeroExit(),
            sleepTimeout(),
            closedOutputExecTimeout(),
            closedOutputChildTimeout(),
            inheritedOutputTimeout(),
            outputLimit(),
            missingExecutable(),
            processListing(),
        ]
        cleanup()
        let failures = results.filter { !$0 }.count
        print(failures == 0 ? "ALL PASS" : "\(failures) FAILED")
        exit(failures == 0 ? 0 : 1)
    }
#endif
}

#if BATTERYBAR_SWIFT_TESTS
final class ShellTests: XCTestCase {
    override class func tearDown() {
        ShellHarness.cleanup()
        super.tearDown()
    }

    func test01Echo() {
        XCTAssertTrue(ShellHarness.echo())
    }

    func test02NonzeroExit() {
        XCTAssertTrue(ShellHarness.nonzeroExit())
    }

    func test03SleepTimeout() {
        XCTAssertTrue(ShellHarness.sleepTimeout())
    }

    func test04ClosedOutputExecTimeout() {
        XCTAssertTrue(ShellHarness.closedOutputExecTimeout())
    }

    func test05ClosedOutputChildTimeout() {
        XCTAssertTrue(ShellHarness.closedOutputChildTimeout())
    }

    func test06InheritedOutputTimeout() {
        XCTAssertTrue(ShellHarness.inheritedOutputTimeout())
    }

    func test07OutputLimit() {
        XCTAssertTrue(ShellHarness.outputLimit())
    }

    func test08MissingExecutable() {
        XCTAssertTrue(ShellHarness.missingExecutable())
    }

    func test09ProcessListing() {
        XCTAssertTrue(ShellHarness.processListing())
    }

    /// Silent: prints no PASS/FAIL line, so check.sh still counts nine checks.
    func testProcessListingAllowsABusyMacButStillCatchesAHang() {
        XCTAssertEqual(ShellHarness.processListingLimit, 5, "ps took 2.43 s on the busy runner Mac; allow up to 5 s")
        XCTAssertLessThan(ShellHarness.processListingLimit, ShellHarness.processListingTimeout,
                          "A hung ps is still ended by the timeout and fails the check")
    }

    /// #584: GitHub's runners spawn a process in about 0.2 s, so a 0.2 s timeout ended in 0.36-0.44 s there
    /// against the 0.35 s limit. HARIS_TIMING_SLACK widens every limit on those machines only.
    func testTimingSlackComesOnlyFromTheEnvironmentAndIsCapped() {
        XCTAssertEqual(ShellHarness.timingSlack([:]), 0, "this Mac keeps the exact limits")
        XCTAssertEqual(ShellHarness.timingSlack(["HARIS_TIMING_SLACK": "0.5"]), 0.5)
        XCTAssertEqual(ShellHarness.timingSlack(["HARIS_TIMING_SLACK": "7"]), 1, "capped at 1 s")
        for bad in ["", "abc", "-1", "nan", "inf"] {
            XCTAssertEqual(ShellHarness.timingSlack(["HARIS_TIMING_SLACK": bad]), 0, "ignored: \(bad)")
        }
        // A sleep 5 that its 0.2 s timeout never ended still fails, even with the most slack.
        XCTAssertLessThan(0.35 + ShellHarness.maxTimingSlack, 5)
    }

    /// A real check reads the slack from its environment, and a quiet one adds no PASS/FAIL line to the nine.
    func testARealCheckTakesTheSlackFromItsEnvironment() {
        func sleepCheck(_ environment: [String: String]) -> Bool {
            ShellHarness.check("sleep 0.4 (slack)", "/bin/sleep", ["0.4"], timeout: 5, expectNil: false, maxSeconds: 0.1,
                               environment: environment, report: false)
        }
        XCTAssertFalse(sleepCheck([:]), "0.4 s is over a 0.1 s limit")
        XCTAssertTrue(sleepCheck(["HARIS_TIMING_SLACK": "1"]), "but within it plus 1 s of slack")
    }

    func testEveryCheckWidensItsTimeLimitByTheSlackOnly() {
        func verdict(_ secs: Double, slack: Double, sameFDs: Bool = true, resultIsNil: Bool = true,
                     expectNil: Bool? = true, leftover: Bool = false) -> Bool {
            ShellHarness.passes(secs: secs, maxSeconds: 0.35, slack: slack, sameFDs: sameFDs, resultIsNil: resultIsNil,
                                expectNil: expectNil, leftover: leftover, leftoverExpected: false)
        }
        XCTAssertFalse(verdict(0.44, slack: 0), "this Mac's exact limit")
        XCTAssertTrue(verdict(0.44, slack: 0.5), "GitHub's runner, as in run 48735672546")
        XCTAssertFalse(verdict(5, slack: ShellHarness.maxTimingSlack), "a timeout that never fired still fails")
        XCTAssertFalse(verdict(0.1, slack: 0.5, sameFDs: false), "the slack never excuses a leaked pipe")
        XCTAssertFalse(verdict(0.1, slack: 0.5, leftover: true), "or a process left running")
        // Codex r1 on PR #587: nor a wrong result, either way.
        XCTAssertFalse(verdict(0.1, slack: 0.5, resultIsNil: true, expectNil: false), "a failed run that should succeed")
        XCTAssertFalse(verdict(0.1, slack: 0.5, resultIsNil: false, expectNil: true), "output from a run that should fail")
        XCTAssertTrue(verdict(0.1, slack: 0.5, resultIsNil: false, expectNil: false), "the right result passes")
    }
}
#endif

#if !BATTERYBAR_SWIFT_TESTS
@main
struct ShellHarnessMain {
    static func main() {
        ShellHarness.main()
    }
}
#endif

import XCTest
@testable import BatteryBarCore

final class ProcessGroupingTests: XCTestCase {
    private let zoomHost = "/Applications/zoom.us.app/Contents/Frameworks/cpthost.app/Contents/MacOS/cpthost"
    private let renderer = "/Applications/Claude.app/Contents/Frameworks/Claude Helper (Renderer).app/Contents/MacOS/Claude Helper (Renderer)"
    private let webContent = "/System/Library/Frameworks/WebKit.framework/Versions/A/XPCServices/com.apple.WebKit.WebContent.xpc/Contents/MacOS/com.apple.WebKit.WebContent"
    private let windowServer = "/System/Library/PrivateFrameworks/SkyLight.framework/Versions/A/Resources/WindowServer"

    func testTheOutermostAppBundleOwnsAProcess() {
        XCTAssertEqual(ProcessGrouping.appBundle(of: zoomHost), "/Applications/zoom.us.app")
        XCTAssertEqual(ProcessGrouping.appBundle(of: renderer), "/Applications/Claude.app")
        XCTAssertEqual(ProcessGrouping.appBundle(of: "/System/Applications/Music.app/Contents/MacOS/Music"), "/System/Applications/Music.app")
        XCTAssertEqual(ProcessGrouping.appBundle(of: "/Users/x/Library/Developer/Xcode/DerivedData/D-abc/Build/Products/Debug/Demo.app/Contents/MacOS/Demo"),
                       "/Users/x/Library/Developer/Xcode/DerivedData/D-abc/Build/Products/Debug/Demo.app")
        XCTAssertEqual(ProcessGrouping.appBundle(of: "/Applications/Safari.app"), "/Applications/Safari.app")
        XCTAssertNil(ProcessGrouping.appBundle(of: "/usr/bin/caffeinate"))
        XCTAssertNil(ProcessGrouping.appBundle(of: webContent))
        XCTAssertNil(ProcessGrouping.appBundle(of: "/Users/x/apps/notes.application/run"))
    }

    func testABundleNameDropsOnlyTheAppExtension() {
        XCTAssertEqual(ProcessGrouping.bundleName("/Applications/zoom.us.app"), "zoom.us")
        XCTAssertEqual(ProcessGrouping.bundleName("/Applications/Adobe Acrobat.app"), "Adobe Acrobat")
        XCTAssertEqual(ProcessGrouping.bundleName("/Applications/Claude.app"), "Claude")
    }

    func testAProcessInsideAnAppBelongsToTheApp() {
        let group = ProcessGrouping.group(path: renderer, name: "Claude Helper (Renderer)")
        XCTAssertEqual(group, ProcessGroup(key: "/Applications/Claude.app", kind: .app, bundlePath: "/Applications/Claude.app", hint: "Claude"))
    }

    func testAnAppWinsOverTheTableForItsOwnProcesses() {
        let preview = "/Applications/Safari Technology Preview.app/Contents/Frameworks/WebKit.framework/XPCServices/com.apple.WebKit.WebContent.xpc/Contents/MacOS/com.apple.WebKit.WebContent"
        let group = ProcessGrouping.group(path: preview, name: "com.apple.WebKit.WebContent")
        XCTAssertEqual(group.kind, .app)
        XCTAssertEqual(group.key, "/Applications/Safari Technology Preview.app")
    }

    func testAPlainNameIsTrustedOnlyInASystemFolder() {
        let bird = ProcessGrouping.group(path: "/opt/homebrew/sbin/bird", name: "bird")
        XCTAssertEqual(bird, ProcessGroup(key: "process:/opt/homebrew/sbin/bird", kind: .tool, bundlePath: nil, hint: "bird"))
        XCTAssertEqual(ProcessGrouping.group(path: "/Users/x/dev/logd", name: "logd").kind, .other)
        XCTAssertEqual(ProcessGrouping.group(path: "/System/Library/PrivateFrameworks/CloudDocsDaemon.framework/Versions/A/Support/bird", name: "bird").hint, "iCloud")
        XCTAssertEqual(ProcessGrouping.group(path: "kernel_task", name: "kernel_task").hint, "macOS kernel", "a name without a full path is still looked up")
        XCTAssertEqual(ProcessGrouping.group(path: nil, name: "WindowServer").hint, "Screen display")
        let relative = ProcessGrouping.group(path: "./externals/bin/logd", name: "logd")
        XCTAssertEqual(relative, ProcessGroup(key: "process:logd", kind: .other, bundlePath: nil, hint: "logd"),
                       "a relative path is someone's own program, not macOS's")
    }

    func testKnownMacOSProcessesShareOnePlainGroup() {
        let server = ProcessGrouping.group(path: windowServer, name: "WindowServer")
        XCTAssertEqual(server, ProcessGroup(key: "system:window-server", kind: .system, bundlePath: nil, hint: "Screen display"))
        let page = ProcessGrouping.group(path: webContent, name: "com.apple.WebKit.WebContent")
        let network = ProcessGrouping.group(path: nil, name: "com.apple.WebKit.Networking")
        XCTAssertEqual(page.kind, .webContent)
        XCTAssertEqual(page.hint, "Web pages")
        XCTAssertEqual(page.key, network.key)
        XCTAssertEqual(ProcessGrouping.group(path: nil, name: "mds_stores").key, ProcessGrouping.group(path: nil, name: "mdworker_shared").key)
    }

    func testAProcessOutsideAnyAppIsMarkedByWhereItLives() {
        let home = "/Users/someone"
        func kind(_ path: String) -> ProcessKind {
            ProcessGrouping.group(path: path, name: (path as NSString).lastPathComponent, home: home).kind
        }
        XCTAssertEqual(kind("/usr/local/bin/node"), .tool)
        XCTAssertEqual(kind("/opt/homebrew/bin/python3"), .tool)
        XCTAssertEqual(kind("/Users/someone/.local/bin/claude"), .tool)
        XCTAssertEqual(kind("/usr/sbin/somed"), .system)
        XCTAssertEqual(kind("/usr/libexec/someagent"), .system)
        XCTAssertEqual(kind("/System/Library/PrivateFrameworks/X.framework/somed"), .system)
        XCTAssertEqual(kind("/Library/Apple/System/Library/somed"), .system)
        XCTAssertEqual(kind("/sbin/launchd2"), .system)
        XCTAssertEqual(kind("/Volumes/Data/tool"), .other)
        XCTAssertEqual(kind("/Users/someone/Projects/run/server"), .other)
        XCTAssertEqual(kind("/Users/other/.local/bin/claude"), .other, "another user's bin folder is not this user's tool")
        XCTAssertEqual(kind("/Users/someoneelse/bin/x"), .other, "a home that only starts the same is another home")
        let tool = ProcessGrouping.group(path: "/Users/someone/.local/bin/claude", name: "claude", home: home)
        XCTAssertEqual(tool, ProcessGroup(key: "process:/Users/someone/.local/bin/claude", kind: .tool, bundlePath: nil, hint: "claude"))
    }

    func testAMissingOrVeryLongPathStillGivesAKeyAndAName() {
        XCTAssertEqual(ProcessGrouping.group(path: nil, name: "somed"), ProcessGroup(key: "process:somed", kind: .other, bundlePath: nil, hint: "somed"))
        let long = "/usr/libexec/" + String(repeating: "deep/", count: 300) + "somed"
        let group = ProcessGrouping.group(path: long, name: "somed")
        XCTAssertEqual(group.key, "process:somed")
        XCTAssertEqual(group.kind, .system, "the kind still comes from the path")
        let unnamed = ProcessGrouping.group(path: nil, name: "")
        XCTAssertFalse(unnamed.key.isEmpty)
        XCTAssertFalse(unnamed.hint.isEmpty)
        XCTAssertNotEqual(unnamed.key, "process:")
        XCTAssertNotEqual(unnamed.key, ProcessGrouping.group(path: nil, name: unnamed.hint).key, "never merged with a program of that name")
        XCTAssertEqual(ProcessGrouping.group(path: "/usr/libexec/somed", name: "").hint, "somed", "the file name stands in for a missing name")
        let longName = String(repeating: "é", count: 600)
        let longKey = ProcessGrouping.group(path: nil, name: longName).key
        XCTAssertLessThanOrEqual(longKey.utf8.count, 1024)
        XCTAssertTrue(longKey.hasPrefix("process:é"))
        XCTAssertNotNil(ProcessRecord(rawExecutableName: "x", cpuPercent: FiniteNumber(1)!, groupKey: longKey), "every key fits a record")
    }

    func testMergingSumsAnAppsProcessesAndKeepsTheBusiestPid() throws {
        func record(_ name: String, _ cpu: Double, _ rss: UInt64?, _ pid: Int32, _ key: String) throws -> ProcessRecord {
            try XCTUnwrap(ProcessRecord(rawExecutableName: name, cpuPercent: XCTUnwrap(FiniteNumber(cpu)), rssBytes: rss, pid: pid,
                                        groupKey: key, kind: .app))
        }
        let merged = ProcessGrouping.merge([
            try record("Claude", 10, 100, 1, "/Applications/Claude.app"),
            try record("Safari", 5, 50, 2, "/Applications/Safari.app"),
            try record("Claude", 40, 300, 3, "/Applications/Claude.app"),
            try record("Claude", 30, 200, 4, "/Applications/Claude.app"),
        ])
        XCTAssertEqual(merged.map(\.groupKey), ["/Applications/Claude.app", "/Applications/Safari.app"])
        XCTAssertEqual(merged[0].cpuPercent.value, 80)
        XCTAssertEqual(merged[0].rssBytes, 600)
        XCTAssertEqual(merged[0].processCount, 3)
        XCTAssertEqual(merged[0].pid, 3)
        XCTAssertEqual(merged[0].rawExecutableName, "Claude")
        XCTAssertEqual(merged[0].kind, .app)
        XCTAssertEqual(merged[1].processCount, 1)
        XCTAssertEqual(merged[1].pid, 2)
    }

    func testThePidFollowsTheBusiestMemberWhateverTheOrder() throws {
        func record(_ cpu: Double, _ pid: Int32) throws -> ProcessRecord {
            try XCTUnwrap(ProcessRecord(rawExecutableName: "x", cpuPercent: XCTUnwrap(FiniteNumber(cpu)), pid: pid, groupKey: "k"))
        }
        XCTAssertEqual(ProcessGrouping.merge([try record(40, 1), try record(10, 2), try record(30, 3)]).first?.pid, 1)
        XCTAssertEqual(ProcessGrouping.merge([try record(10, 1), try record(30, 2), try record(20, 3)]).first?.pid, 2)
    }

    func testMergingKeepsTheFirstPidOnACpuTieAndUnknownMemoryStaysUnknown() throws {
        let a = try XCTUnwrap(ProcessRecord(rawExecutableName: "x", cpuPercent: XCTUnwrap(FiniteNumber(7)), rssBytes: nil, pid: 11, groupKey: "k"))
        let b = try XCTUnwrap(ProcessRecord(rawExecutableName: "x", cpuPercent: XCTUnwrap(FiniteNumber(7)), rssBytes: 5, pid: 12, groupKey: "k"))
        let merged = ProcessGrouping.merge([a, b])
        XCTAssertEqual(merged.count, 1)
        XCTAssertEqual(merged[0].pid, 11)
        XCTAssertNil(merged[0].rssBytes, "a sum with an unknown part is unknown, never a guess")
    }

    func testRecordsWithoutAKeyMergeOnlyWithTheSameName() throws {
        let a = try XCTUnwrap(ProcessRecord(rawExecutableName: "x", cpuPercent: XCTUnwrap(FiniteNumber(1)), pid: 1))
        let b = try XCTUnwrap(ProcessRecord(rawExecutableName: "y", cpuPercent: XCTUnwrap(FiniteNumber(2)), pid: 2))
        let c = try XCTUnwrap(ProcessRecord(rawExecutableName: "x", cpuPercent: XCTUnwrap(FiniteNumber(3)), pid: 3))
        XCTAssertEqual(ProcessGrouping.merge([a, b, c]).map(\.rawExecutableName), ["x", "y"])
        XCTAssertEqual(ProcessGrouping.merge([a, b, c]).first?.processCount, 2)
    }

    func testAGroupWhoseMemoryWouldOverflowIsDropped() throws {
        let big = try XCTUnwrap(ProcessRecord(rawExecutableName: "x", cpuPercent: XCTUnwrap(FiniteNumber(1)), rssBytes: UInt64.max, pid: 1, groupKey: "k"))
        let more = try XCTUnwrap(ProcessRecord(rawExecutableName: "x", cpuPercent: XCTUnwrap(FiniteNumber(1)), rssBytes: 1, pid: 2, groupKey: "k"))
        let other = try XCTUnwrap(ProcessRecord(rawExecutableName: "y", cpuPercent: XCTUnwrap(FiniteNumber(1)), rssBytes: 1, pid: 3, groupKey: "j"))
        XCTAssertEqual(ProcessGrouping.merge([big, more, other]).map(\.groupKey), ["j"])
    }

    func testTheGenericMergeCombinesInFirstAppearanceOrder() {
        let merged = ProcessGrouping.merge([("a", 1), ("b", 2), ("a", 3), ("c", 4), ("b", 5)], key: { $0.0 }) { ($0.0, $0.1 + $1.1) }
        XCTAssertEqual(merged.map(\.0), ["a", "b", "c"])
        XCTAssertEqual(merged.map(\.1), [4, 7, 4])
        let dropped = ProcessGrouping.merge([("a", 1), ("a", 2), ("b", 3)], key: { $0.0 }) { _, _ in nil }
        XCTAssertEqual(dropped.map(\.0), ["b"])
    }
}

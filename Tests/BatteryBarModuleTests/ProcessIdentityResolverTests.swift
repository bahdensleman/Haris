import XCTest
import AppKit
import BatteryBarCore
@testable import BatteryBar

/// B7 step 4 (Issue #466): one cached resolver names every process row.
/// A fake environment only: never the Mac's real running apps, pids or files.
final class ProcessIdentityResolverTests: XCTestCase {
    private final class Fake {
        var apps: [RunningAppInfo] = []
        var paths: [Int32: String] = [:]
        var lookups: [Int32] = []
        var clock: Double = 1000
        var changed: (() -> Void)?
        var stopped = false
        var bundles: [String: ClosedBundle] = [:]
        var bundleReads: [String] = []

        var environment: ProcessIdentityEnvironment {
            ProcessIdentityEnvironment(
                runningApps: { self.apps },
                pathForPID: { self.lookups.append($0); return self.paths[$0] },
                observeRunningApps: { self.changed = $0; return { self.stopped = true } },
                now: { self.clock },
                home: "/Users/fixture",
                bundleInfo: { self.bundleReads.append($0); return self.bundles[$0] })
        }
    }

    private let fake = Fake()
    private let claudeIcon = NSImage(size: NSSize(width: 16, height: 16))
    private let zoomIcon = NSImage(size: NSSize(width: 16, height: 16))
    private let safariIcon = NSImage(size: NSSize(width: 16, height: 16))

    private func resolver() -> ProcessIdentityResolver { ProcessIdentityResolver(environment: fake.environment) }

    private func record(_ hint: String, key: String?, kind: ProcessKind?) throws -> ProcessRecord {
        try XCTUnwrap(ProcessRecord(rawExecutableName: hint, cpuPercent: try XCTUnwrap(FiniteNumber(5)), pid: 1, groupKey: key, kind: kind))
    }

    func testARunningAppGetsItsOwnNameAndIconWithNoMark() throws {
        fake.apps = [RunningAppInfo(bundlePath: "/Applications/zoom.us.app", name: "Zoom Workplace", icon: zoomIcon)]
        let identity = resolver().identity(for: try record("zoom.us", key: "/Applications/zoom.us.app", kind: .app))
        XCTAssertEqual(identity.key, "/Applications/zoom.us.app")
        XCTAssertEqual(identity.name, "Zoom Workplace", "the name macOS shows, not the bundle file name")
        XCTAssertTrue(identity.icon === zoomIcon, "the running app's own icon object")
        XCTAssertNil(identity.mark)
        XCTAssertEqual(identity.kind, .app)
        XCTAssertTrue(identity.isRunningApp)
    }

    func testAnAppThatIsNotRunningGetsItsBundleNameAndTheGenericAppIcon() throws {
        fake.apps = [RunningAppInfo(bundlePath: "/Applications/Claude.app", name: "Claude", icon: claudeIcon)]
        let resolver = resolver()
        let identity = resolver.identity(for: try record("Old Tool", key: "/Applications/Old Tool.app", kind: .app))
        XCTAssertEqual(identity.name, "Old Tool")
        XCTAssertNotNil(identity.icon)
        XCTAssertTrue(identity.icon === resolver.genericIcon(for: .app))
        XCTAssertNil(identity.mark)
        XCTAssertFalse(identity.isRunningApp)
        let unnamed = RunningAppInfo(bundlePath: "/Applications/Quiet.app", name: "", icon: nil)
        fake.apps = [unnamed]
        let quiet = self.resolver().identity(for: try record("Quiet", key: "/Applications/Quiet.app", kind: .app))
        XCTAssertEqual(quiet.name, "Quiet", "an app without a localized name keeps its bundle name")
        XCTAssertNotNil(quiet.icon, "and a generic icon instead of none")
    }

    func testSystemRowsGetTheTableNameTheSystemMarkAndAGear() throws {
        let resolver = resolver()
        let spotlight = resolver.identity(for: try record("Spotlight", key: "system:spotlight", kind: .system))
        XCTAssertEqual(spotlight.name, "Spotlight")
        XCTAssertEqual(spotlight.mark, "System")
        XCTAssertEqual(spotlight.kind, .system)
        XCTAssertNotNil(spotlight.icon)
        XCTAssertTrue(spotlight.icon === resolver.genericIcon(for: .system))
        XCTAssertFalse(spotlight.isRunningApp)
        let pages = resolver.identity(for: try record("Web pages", key: "system:web-pages", kind: .webContent))
        XCTAssertEqual(pages.name, "Web pages")
        XCTAssertNil(pages.mark, "web pages are the user's own pages, not a system part")
        XCTAssertTrue(pages.icon === resolver.genericIcon(for: .webContent))
    }

    func testEachKindHasItsOwnSymbol() {
        XCTAssertEqual(ProcessIdentityResolver.symbolNames, [
            .system: "gearshape", .webContent: "globe", .tool: "terminal", .app: "app.dashed", .other: "questionmark.app.dashed",
        ])
        let resolver = resolver()
        let icons = [ProcessKind.app, .system, .webContent, .tool, .other].map { resolver.genericIcon(for: $0) }
        XCTAssertTrue(icons.allSatisfy { $0 != nil })
        XCTAssertEqual(Set(icons.compactMap { $0.map(ObjectIdentifier.init) }).count, 5, "five different symbols")
        XCTAssertTrue(resolver.genericIcon(for: .tool) === resolver.genericIcon(for: .tool), "created once")
    }

    func testProcessRowsAreMarkedByKind() throws {
        let resolver = resolver()
        let tool = resolver.identity(for: try record("yes", key: "process:/usr/local/bin/yes", kind: .tool))
        XCTAssertEqual(tool.name, "yes")
        XCTAssertEqual(tool.mark, "Tool")
        XCTAssertTrue(tool.icon === resolver.genericIcon(for: .tool))
        let daemon = resolver.identity(for: try record("somed", key: "process:/usr/sbin/somed", kind: .system))
        XCTAssertEqual(daemon.mark, "System")
        XCTAssertTrue(daemon.icon === resolver.genericIcon(for: .system))
        let other = resolver.identity(for: try record("tool", key: "process:/Volumes/Data/tool", kind: .other))
        XCTAssertNil(other.mark)
        XCTAssertTrue(other.icon === resolver.genericIcon(for: .other))
        let old = resolver.identity(for: try record("Legacy", key: nil, kind: nil))
        XCTAssertEqual(old.key, "process:Legacy", "a record without a group key is its own row")
        XCTAssertEqual(old.name, "Legacy")
        XCTAssertEqual(old.kind, .other)
        XCTAssertNil(old.mark)
    }

    func testNamesAreSanitized() throws {
        fake.apps = [RunningAppInfo(bundlePath: "/Applications/Claude.app", name: "Cla\u{7}ude\u{202E}", icon: claudeIcon)]
        let resolver = resolver()
        XCTAssertEqual(resolver.identity(for: try record("Claude", key: "/Applications/Claude.app", kind: .app)).name, "Claude")
        XCTAssertEqual(resolver.identity(for: try record("so\u{2028}med", key: "process:/usr/sbin/somed", kind: .system)).name, "somed")
        XCTAssertEqual(resolver.identity(for: try record("\u{200B}", key: "process:/opt/x", kind: .tool)).name, "Unknown",
                       "never an empty name")
    }

    func testAPIDRowIsLookedUpOncePerPIDAndNameAndGrouped() {
        fake.apps = [RunningAppInfo(bundlePath: "/Applications/Claude.app", name: "Claude", icon: claudeIcon)]
        fake.paths = [
            42: "/Applications/Claude.app/Contents/Frameworks/Claude Helper.app/Contents/MacOS/Claude Helper",
            9: "/Users/fixture/.local/bin/claude",
        ]
        let resolver = resolver()
        for _ in 0..<3 {
            let helper = resolver.identity(pid: 42, name: "Claude Helper")
            XCTAssertEqual(helper.key, "/Applications/Claude.app")
            XCTAssertEqual(helper.name, "Claude")
            XCTAssertTrue(helper.icon === claudeIcon)
        }
        XCTAssertEqual(fake.lookups, [42])
        _ = resolver.identity(pid: 42, name: "Claude Helper (GPU)")
        XCTAssertEqual(fake.lookups, [42, 42], "another name on the same pid is another process")
        XCTAssertEqual(resolver.identity(pid: 9, name: "claude").mark, "Tool", "the user's own bin folder")
        let server = resolver.identity(pid: 7, name: "WindowServer")
        _ = resolver.identity(pid: 7, name: "WindowServer")
        XCTAssertEqual(server.key, "system:window-server", "with no path the plain-name table still applies")
        XCTAssertEqual(server.name, "Screen display")
        XCTAssertEqual(server.mark, "System")
        XCTAssertEqual(fake.lookups.filter { $0 == 7 }.count, 1, "a missing path is remembered too")
    }

    func testKeepPIDsDropsStalePathsSoAReusedPIDIsLookedUpAgain() {
        fake.paths = [42: "/Applications/Claude.app/Contents/MacOS/Claude"]
        let resolver = resolver()
        _ = resolver.identity(pid: 42, name: "tool")
        resolver.keepPIDs([42, 50])
        _ = resolver.identity(pid: 42, name: "tool")
        XCTAssertEqual(fake.lookups, [42], "a live pid keeps its path")
        resolver.keepPIDs([50])
        fake.paths[42] = "/usr/local/bin/tool"
        let reused = resolver.identity(pid: 42, name: "tool")
        XCTAssertEqual(fake.lookups, [42, 42])
        XCTAssertEqual(reused.key, "process:/usr/local/bin/tool", "the new program, not the old app")
        XCTAssertEqual(reused.mark, "Tool")
    }

    func testRunningAppsAreReadOncePerSnapshot() throws {
        fake.apps = [RunningAppInfo(bundlePath: "/Applications/Claude.app", name: "Claude", icon: claudeIcon)]
        let resolver = resolver()
        XCTAssertNotNil(fake.changed, "the resolver listens for launches and quits")
        XCTAssertEqual(resolver.snapshotCount, 0, "nothing is read before a row needs it")
        let claude = try record("Claude", key: "/Applications/Claude.app", kind: .app)
        let zoom = try record("zoom.us", key: "/Applications/zoom.us.app", kind: .app)
        for i in 0..<50 {
            _ = resolver.identity(for: i.isMultiple(of: 2) ? claude : zoom)
            _ = resolver.identity(forKey: "/Applications/Other\(i).app", hint: nil)
        }
        XCTAssertEqual(resolver.snapshotCount, 1, "never once per row")
        XCTAssertFalse(resolver.identity(for: zoom).isRunningApp)

        fake.apps.append(RunningAppInfo(bundlePath: "/Applications/zoom.us.app", name: "Zoom", icon: zoomIcon))
        XCTAssertFalse(resolver.identity(for: zoom).isRunningApp, "unchanged until macOS says so")
        fake.changed?()
        XCTAssertEqual(resolver.snapshotCount, 1, "the notification only marks it stale")
        let launched = resolver.identity(for: zoom)
        XCTAssertEqual(resolver.snapshotCount, 2)
        XCTAssertTrue(launched.isRunningApp)
        XCTAssertTrue(launched.icon === zoomIcon)

        fake.apps = []
        fake.clock += 59
        XCTAssertTrue(resolver.identity(for: claude).isRunningApp)
        XCTAssertEqual(resolver.snapshotCount, 2)
        fake.clock += 2
        let quit = resolver.identity(for: claude)
        XCTAssertEqual(resolver.snapshotCount, 3, "a safety net for apps macOS does not announce")
        XCTAssertFalse(quit.isRunningApp)
        XCTAssertTrue(quit.icon === resolver.genericIcon(for: .app))
    }

    func testTheResolverStopsListeningWhenItGoes() {
        var resolver: ProcessIdentityResolver? = self.resolver()
        XCTAssertNotNil(resolver)
        XCTAssertFalse(fake.stopped)
        resolver = nil
        XCTAssertTrue(fake.stopped)
    }

    func testAStoredKeyIsNamedWithoutALiveProcess() {
        fake.apps = [RunningAppInfo(bundlePath: "/Applications/Claude.app", name: "Claude", icon: claudeIcon)]
        let resolver = resolver()
        let running = resolver.identity(forKey: "/Applications/Claude.app", hint: nil)
        XCTAssertEqual(running.name, "Claude")
        XCTAssertEqual(running.kind, .app)
        XCTAssertTrue(running.isRunningApp)
        let gone = resolver.identity(forKey: "/Applications/Gone.app", hint: nil)
        XCTAssertEqual(gone.name, "Gone")
        XCTAssertEqual(gone.kind, .app)
        XCTAssertFalse(gone.isRunningApp)
        XCTAssertTrue(gone.icon === resolver.genericIcon(for: .app))

        let spotlight = resolver.identity(forKey: "system:spotlight", hint: nil)
        XCTAssertEqual(spotlight.name, "Spotlight", "the table name even when the process is gone")
        XCTAssertEqual(spotlight.mark, "System")
        XCTAssertEqual(spotlight.kind, .system)
        let pages = resolver.identity(forKey: "system:web-pages", hint: nil)
        XCTAssertEqual(pages.kind, .webContent)
        XCTAssertNil(pages.mark)
        XCTAssertEqual(resolver.identity(forKey: "system:retired-id", hint: "Old name").name, "Old name",
                       "an id a later version dropped keeps its saved hint")
        XCTAssertEqual(resolver.identity(forKey: "system:retired-id", hint: nil).name, "retired-id")

        let daemon = resolver.identity(forKey: "process:/usr/bin/x", hint: nil)
        XCTAssertEqual(daemon.name, "x")
        XCTAssertEqual(daemon.mark, "System")
        XCTAssertEqual(resolver.identity(forKey: "process:/usr/local/bin/yes", hint: nil).mark, "Tool")
        XCTAssertEqual(resolver.identity(forKey: "process:node", hint: nil).name, "node")
        XCTAssertEqual(resolver.identity(forKey: "unnamed:", hint: nil).name, "Unknown")
    }

    func testTheSameKeyAndHintWithAnotherKindKeepsItsOwnMark() throws {
        // A path too long for its key leaves "process:<name>"; the record still knows it is a tool.
        let resolver = resolver()
        let stored = resolver.identity(forKey: "process:longtool", hint: "longtool")
        let live = resolver.identity(for: try record("longtool", key: "process:longtool", kind: .tool))
        XCTAssertNil(stored.mark)
        XCTAssertEqual(live.mark, "Tool", "the first lookup must not decide the other's mark")
        XCTAssertTrue(live.icon === resolver.genericIcon(for: .tool))
    }

    func testARecordWithAKeyButNoKindIsNamedFromItsKey() throws {
        let resolver = resolver()
        let spotlight = resolver.identity(for: try record("Spotlight", key: "system:spotlight", kind: nil))
        XCTAssertEqual(spotlight.mark, "System")
        XCTAssertEqual(spotlight.kind, .system)
        XCTAssertEqual(resolver.identity(for: try record("yes", key: "process:/usr/local/bin/yes", kind: nil)).mark, "Tool")
        XCTAssertEqual(resolver.identity(for: try record("Claude", key: "/Applications/Claude.app", kind: nil)).kind, .app)
    }

    func testAnAppWithASystemAppsNameKeepsItsOwnIcon() throws {
        let theirs = NSImage(size: NSSize(width: 16, height: 16))
        fake.apps = [
            RunningAppInfo(bundlePath: "/System/Applications/Calendar.app", name: "Calendar", icon: zoomIcon),
            RunningAppInfo(bundlePath: "/Applications/Calendar.app", name: "Calendar Pro", icon: theirs),
        ]
        let resolver = resolver()
        let system = resolver.identity(for: try record("Calendar", key: "/System/Applications/Calendar.app", kind: .app))
        let other = resolver.identity(for: try record("Calendar", key: "/Applications/Calendar.app", kind: .app))
        XCTAssertTrue(system.icon === zoomIcon)
        XCTAssertEqual(other.name, "Calendar Pro", "an exact path wins over the folded spelling")
        XCTAssertTrue(other.icon === theirs)
    }

    func testPIDPathsStayBoundedWhenNobodyPrunesThem() {
        let resolver = resolver()
        let cap = ProcessIdentityResolver.maxPIDPaths
        for pid in 1...Int32(cap + 1) { _ = resolver.identity(pid: pid, name: "worker") }
        XCTAssertEqual(fake.lookups.count, cap + 1)
        _ = resolver.identity(pid: 1, name: "worker")
        XCTAssertEqual(fake.lookups.count, cap + 2, "past the cap the old paths are forgotten, not kept forever")
        _ = resolver.identity(pid: 1, name: "worker")
        XCTAssertEqual(fake.lookups.count, cap + 2)
    }

    func testSafariFromItsCryptexPathMatchesTheRunningApp() throws {
        // ps reports Safari inside its Cryptex; macOS may report the bundle there or at its usual place.
        let cryptex = "/System/Volumes/Preboot/Cryptexes/App/System/Applications/Safari.app"
        let safari = try record("Safari", key: cryptex, kind: .app)
        for reported in [cryptex, "/Applications/Safari.app", "/System/Applications/Safari.app", "/System/Cryptexes/App/System/Applications/Safari.app"] {
            fake.apps = [RunningAppInfo(bundlePath: reported, name: "Safari", icon: safariIcon)]
            let identity = resolver().identity(for: safari)
            XCTAssertTrue(identity.isRunningApp, reported)
            XCTAssertTrue(identity.icon === safariIcon, reported)
            XCTAssertEqual(identity.key, cryptex, "the key stays as grouped")
        }
        fake.apps = [RunningAppInfo(bundlePath: "/Volumes/Old/Applications/Safari.app", name: "Safari", icon: safariIcon)]
        XCTAssertFalse(resolver().identity(for: safari).isRunningApp, "another copy elsewhere is another app")
    }

    // MARK: - B7 follow-up (Issue #483): an app that is not open shows its own icon

    private let xcodeIcon = NSImage(size: NSSize(width: 16, height: 16))

    func testAnAppThatIsNotOpenShowsItsBundlesIconReadOnce() throws {
        fake.bundles = ["/Applications/Xcode.app": ClosedBundle(name: nil, icon: xcodeIcon)]
        let resolver = resolver()
        let xcode = try record("Xcode", key: "/Applications/Xcode.app", kind: .app)
        let first = resolver.identity(for: xcode)
        XCTAssertTrue(first.icon === xcodeIcon, "Xcode's build tools run while Xcode is closed")
        XCTAssertEqual(first.name, "Xcode")
        XCTAssertNil(first.mark)
        XCTAssertFalse(first.isRunningApp)
        fake.clock += ProcessIdentityResolver.maxAge + 1
        fake.changed?()
        XCTAssertTrue(resolver.identity(for: xcode).icon === xcodeIcon)
        XCTAssertTrue(resolver.identity(forKey: "/Applications/Xcode.app", hint: nil).icon === xcodeIcon)
        XCTAssertEqual(fake.bundleReads, ["/Applications/Xcode.app"], "Read once, though the running apps were read again")
    }

    func testARunningAppIsNeverReadFromItsBundle() throws {
        fake.apps = [RunningAppInfo(bundlePath: "/Applications/zoom.us.app", name: "Zoom Workplace", icon: zoomIcon)]
        fake.bundles = ["/Applications/zoom.us.app": ClosedBundle(name: nil, icon: xcodeIcon)]
        let identity = resolver().identity(for: try record("zoom.us", key: "/Applications/zoom.us.app", kind: .app))
        XCTAssertTrue(identity.icon === zoomIcon)
        XCTAssertEqual(fake.bundleReads, [])
    }

    func testOnlyFoldersThatNeverAskForPermissionAreRead() {
        let allowed = ["/Applications/Xcode.app", "/System/Applications/Utilities/Terminal.app",
                       "/System/Volumes/Data/Applications/Sample.app", "/Library/Application Support/Vendor/Agent.app",
                       "/Users/fixture/Applications/Tool.app",
                       "/Users/fixture/Library/Application Support/Claude/claude-code/2.1/claude.app",
                       "/Users/fixture/Library/Developer/Xcode/DerivedData/P/Build/Products/Debug/PassportKitReferenceApp.app"]
        let refused = ["/Users/fixture/Downloads/Thing.app", "/Users/fixture/Desktop/Thing.app", "/Users/fixture/Documents/Thing.app",
                       "/Users/fixture/Library/Mobile Documents/com~apple~CloudDocs/Thing.app",
                       "/Users/fixture/Library/CloudStorage/Drive/Thing.app",
                       "/Users/fixture/Library/Containers/com.other/Data/Thing.app",
                       "/Users/fixture/Library/Group Containers/group.other/Thing.app",
                       "/Volumes/USB/Thing.app", "/System/Volumes/Data/Users/fixture/Downloads/Thing.app",
                       "/Applications/../Users/fixture/Downloads/Thing.app", "/Users/other/Applications/Thing.app",
                       "/private/tmp/Thing.app", "/Users/fixture/Library/Developer/..", "/Applications/Thing.app/.",
                       "/System/Volumes/Data/System/Volumes/Data/Users/fixture/Downloads/Thing.app"]
        for path in allowed + refused { fake.bundles[path] = ClosedBundle(name: nil, icon: xcodeIcon) }
        let resolver = resolver()
        for path in allowed + refused { _ = resolver.identity(forKey: path, hint: nil) }
        XCTAssertEqual(fake.bundleReads, allowed, "A protected folder would raise a privacy prompt")
        for path in refused {
            XCTAssertTrue(resolver.identity(forKey: path, hint: nil).icon === resolver.genericIcon(for: .app), path)
        }
    }

    func testAMissingIconKeepsTheGenericSymbolAndIsNotAskedAgain() {
        let resolver = resolver()
        let first = resolver.identity(forKey: "/Applications/Gone.app", hint: nil)
        fake.clock += ProcessIdentityResolver.maxAge + 1
        let second = resolver.identity(forKey: "/Applications/Gone.app", hint: nil)
        XCTAssertTrue(first.icon === resolver.genericIcon(for: .app))
        XCTAssertTrue(second.icon === resolver.genericIcon(for: .app))
        XCTAssertEqual(fake.bundleReads, ["/Applications/Gone.app"])
    }

    func testClosedBundlesStayBounded() {
        let resolver = resolver()
        for i in 0...ProcessIdentityResolver.maxClosedBundles { _ = resolver.identity(forKey: "/Applications/A\(i).app", hint: nil) }
        fake.clock += ProcessIdentityResolver.maxAge + 1
        _ = resolver.identity(forKey: "/Applications/A0.app", hint: nil)
        XCTAssertEqual(fake.bundleReads.count, ProcessIdentityResolver.maxClosedBundles + 2, "Past the bound the cache starts again")
    }

    func testOneBundleIsReadOnceUnderEitherSpelling() {
        let resolver = resolver()
        _ = resolver.identity(forKey: "/System/Volumes/Data/Applications/Sample.app", hint: nil)
        _ = resolver.identity(forKey: "/Applications/Sample.app", hint: nil)
        XCTAssertEqual(fake.bundleReads, ["/System/Volumes/Data/Applications/Sample.app"])
    }

    func testARunningAppWithoutAnIconFallsBackToItsBundle() {
        fake.apps = [RunningAppInfo(bundlePath: "/Applications/Quiet.app", name: "Quiet", icon: nil)]
        fake.bundles = ["/Applications/Quiet.app": ClosedBundle(name: nil, icon: xcodeIcon)]
        let identity = resolver().identity(forKey: "/Applications/Quiet.app", hint: nil)
        XCTAssertTrue(identity.icon === xcodeIcon)
        XCTAssertTrue(identity.isRunningApp)
    }

    /// The live reader in the test's own temporary folder: never the owner's files.
    func testTheLiveReaderReadsOnlyARealBundleReachedWithoutALink() throws {
        let files = FileManager.default
        // realpath, not resolvingSymlinksInPath, which gives back "/var" (itself a link) for "/private/var".
        let temporary = try XCTUnwrap(realpath(NSTemporaryDirectory(), nil))
        defer { free(temporary) }
        let root = URL(fileURLWithPath: String(cString: temporary)).appendingPathComponent("haris-icons-\(UUID().uuidString)")
        defer { try? files.removeItem(at: root) }
        func bundle(_ name: String, _ info: [String: String]) throws -> URL {
            let url = root.appendingPathComponent(name)
            try files.createDirectory(at: url.appendingPathComponent("Contents"), withIntermediateDirectories: true)
            try (info as NSDictionary).write(to: url.appendingPathComponent("Contents/Info.plist"))
            return url
        }
        let tool = try bundle("Tool.app", ["CFBundleName": "Claude Code"])
        let app = try bundle("App.app", ["CFBundleName": "Sample", "CFBundleDisplayName": "Sample Studio", "CFBundleIconFile": "AppIcon"])
        let named = try bundle("Named.app", ["CFBundleName": "Sample", "CFBundleIconName": "AppIcon"])
        try files.createSymbolicLink(at: root.appendingPathComponent("Link.app"), withDestinationURL: tool)
        try files.createSymbolicLink(at: root.appendingPathComponent("Linked"), withDestinationURL: root)
        let inner = root.appendingPathComponent("Inner.app")
        try files.createDirectory(at: inner, withIntermediateDirectories: true)
        try files.createSymbolicLink(at: inner.appendingPathComponent("Contents"), withDestinationURL: tool.appendingPathComponent("Contents"))
        let read = ProcessIdentityEnvironment.live().bundleInfo

        let plain = try XCTUnwrap(read(tool.path))
        XCTAssertEqual(plain.name, "Claude Code")
        XCTAssertNil(plain.icon, "A bundle that declares no icon gets none from NSWorkspace's blank one")
        let iconic = try XCTUnwrap(read(app.path))
        XCTAssertEqual(iconic.name, "Sample Studio", "The display name comes first")
        XCTAssertNotNil(iconic.icon)
        XCTAssertNotNil(try XCTUnwrap(read(named.path)).icon, "An asset-catalog icon counts")
        XCTAssertNil(read(root.appendingPathComponent("Link.app").path), "A link could lead into Downloads")
        XCTAssertNil(read(root.appendingPathComponent("Linked/Tool.app").path), "So could a linked folder on the way")
        XCTAssertNil(read(inner.path), "Or a linked Contents inside the bundle")
        XCTAssertNil(read(root.appendingPathComponent("Missing.app").path), "A deleted app keeps the app symbol, not a blank page")
    }

    /// Review r1 (Issue #486): an Info.plist is read only when it is a small plain file, opened without
    /// following a link or waiting on a pipe; names are cleaned and kept short. The test's own folder only.
    func testTheLiveReaderReadsOnlyASmallPlainInfoPlist() throws {
        let files = FileManager.default
        let temporary = try XCTUnwrap(realpath(NSTemporaryDirectory(), nil))
        defer { free(temporary) }
        let root = URL(fileURLWithPath: String(cString: temporary)).appendingPathComponent("haris-plists-\(UUID().uuidString)")
        defer { try? files.removeItem(at: root) }
        func contents(_ name: String) throws -> URL {
            let url = root.appendingPathComponent(name).appendingPathComponent("Contents")
            try files.createDirectory(at: url, withIntermediateDirectories: true)
            return url
        }
        let read = ProcessIdentityEnvironment.live().bundleInfo

        let pipe = try contents("Pipe.app").appendingPathComponent("Info.plist")
        XCTAssertEqual(mkfifo(pipe.path, 0o600), 0)
        var answered: ClosedBundle??
        let done = expectation(description: "a pipe never stalls the read")
        DispatchQueue.global().async { let info = read(root.appendingPathComponent("Pipe.app").path); DispatchQueue.main.async { answered = .some(info); done.fulfill() } }
        wait(for: [done], timeout: 3)
        // Unblocks a reader that waited, so a failing run still ends.
        let writer = open(pipe.path, O_WRONLY | O_NONBLOCK)
        if writer >= 0 { close(writer) }
        XCTAssertNotNil(answered, "The read must not wait on a pipe")
        XCTAssertNil(answered ?? nil, "A pipe is not an Info.plist")

        let huge = try contents("Huge.app")
        try (["CFBundleName": String(repeating: "x", count: 2 << 20)] as NSDictionary).write(to: huge.appendingPathComponent("Info.plist"))
        XCTAssertNil(read(root.appendingPathComponent("Huge.app").path), "A plist over the size cap is not read")

        try files.createDirectory(at: try contents("Folder.app").appendingPathComponent("Info.plist"), withIntermediateDirectories: true)
        XCTAssertNil(read(root.appendingPathComponent("Folder.app").path), "A folder is not an Info.plist")

        let real = try contents("Real.app")
        try (["CFBundleName": "Real"] as NSDictionary).write(to: real.appendingPathComponent("Info.plist"))
        let linked = try contents("LinkedPlist.app")
        try files.createSymbolicLink(at: linked.appendingPathComponent("Info.plist"), withDestinationURL: real.appendingPathComponent("Info.plist"))
        XCTAssertNil(read(root.appendingPathComponent("LinkedPlist.app").path), "A linked Info.plist could lead into Downloads")

        let blank = try contents("Blank.app")
        try (["CFBundleDisplayName": "\u{200B}\n", "CFBundleName": "Plain Name"] as NSDictionary).write(to: blank.appendingPathComponent("Info.plist"))
        XCTAssertEqual(read(root.appendingPathComponent("Blank.app").path)?.name, "Plain Name", "A display name that cleans to nothing gives way")

        let long = try contents("Long.app")
        try (["CFBundleName": String(repeating: "N", count: 300)] as NSDictionary).write(to: long.appendingPathComponent("Info.plist"))
        XCTAssertEqual(read(root.appendingPathComponent("Long.app").path)?.name?.count, ProcessIdentityEnvironment.maxNameLength)

        let odd = try contents("Odd.app")
        try (["CFBundleName": 42, "CFBundleIconFile": 7] as NSDictionary).write(to: odd.appendingPathComponent("Info.plist"))
        let oddInfo = try XCTUnwrap(read(root.appendingPathComponent("Odd.app").path))
        XCTAssertNil(oddInfo.name, "Only text is a name")
        XCTAssertNil(oddInfo.icon, "Only text declares an icon")
    }

    func testARunningAppWithoutAnIconAndABundleWithoutOneGetsTheTerminalSymbol() {
        fake.apps = [RunningAppInfo(bundlePath: "/Applications/Quiet.app", name: "", icon: nil)]
        fake.bundles = ["/Applications/Quiet.app": ClosedBundle(name: "Quiet Tool", icon: nil)]
        let resolver = resolver()
        let identity = resolver.identity(forKey: "/Applications/Quiet.app", hint: nil)
        XCTAssertTrue(identity.icon === resolver.genericIcon(for: .tool))
        XCTAssertTrue(identity.isRunningApp)
        XCTAssertEqual(identity.name, "Quiet Tool", "An empty Launch Services name gives way to the bundle's")
    }

    // MARK: - B7 follow-up (Issue #486): a closed bundle's own name, and Terminal when it has no icon

    func testAClosedBundleIsNamedFromItsInfoAndATooliconStandsInForNone() {
        let path = "/Users/fixture/Library/Application Support/Claude/claude-code/2.1.308/a93ded4b1b47/claude.app"
        fake.bundles = [path: ClosedBundle(name: "Claude Code", icon: nil),
                        "/Applications/Xcode.app": ClosedBundle(name: "Xcode", icon: xcodeIcon)]
        let resolver = resolver()
        let code = resolver.identity(forKey: path, hint: "claude")
        XCTAssertEqual(code.name, "Claude Code")
        XCTAssertTrue(code.icon === resolver.genericIcon(for: .tool), "Not macOS's blank app icon")
        XCTAssertNil(code.mark)
        XCTAssertFalse(code.isRunningApp)
        let xcode = resolver.identity(forKey: "/Applications/Xcode.app", hint: nil)
        XCTAssertEqual(xcode.name, "Xcode")
        XCTAssertTrue(xcode.icon === xcodeIcon)
    }

    func testARunningAppKeepsItsOwnNameAndAnUnreadBundleItsFolderName() {
        fake.apps = [RunningAppInfo(bundlePath: "/Applications/zoom.us.app", name: "Zoom Workplace", icon: zoomIcon)]
        fake.bundles = ["/Applications/zoom.us.app": ClosedBundle(name: "zoom.us", icon: xcodeIcon),
                        "/Users/fixture/Downloads/Thing.app": ClosedBundle(name: "Fancy Thing", icon: nil)]
        let resolver = resolver()
        XCTAssertEqual(resolver.identity(forKey: "/Applications/zoom.us.app", hint: nil).name, "Zoom Workplace")
        let refused = resolver.identity(forKey: "/Users/fixture/Downloads/Thing.app", hint: nil)
        XCTAssertEqual(refused.name, "Thing", "A protected folder is never read")
        XCTAssertTrue(refused.icon === resolver.genericIcon(for: .app))
        XCTAssertTrue(resolver.identity(forKey: "/Applications/Gone.app", hint: nil).icon === resolver.genericIcon(for: .app),
                      "A missing bundle keeps the app symbol")
        XCTAssertEqual(fake.bundleReads, ["/Applications/Gone.app"])
    }

    func testABundlesOwnNameIsSanitizedLikeEveryName() {
        fake.bundles = ["/Applications/Odd.app": ClosedBundle(name: "Xco\u{202E}de", icon: nil),
                        "/Applications/Blank.app": ClosedBundle(name: "  ", icon: nil)]
        let resolver = resolver()
        XCTAssertEqual(resolver.identity(forKey: "/Applications/Odd.app", hint: nil).name, Fmt.sanitized("Xco\u{202E}de"))
        XCTAssertEqual(resolver.identity(forKey: "/Applications/Blank.app", hint: nil).name, "Blank", "An empty name falls back")
    }

    func testTheBusyAppAlertUsesTheBundlesName() {
        let path = "/Users/fixture/Library/Application Support/Claude/claude-code/2.1.308/a93ded4b1b47/claude.app"
        fake.bundles = [path: ClosedBundle(name: "Claude Code", icon: nil)]
        let sampler = LiveProcessSampler.named(by: resolver(), clock: { 100 },
                                               ps: { _ in Data("  7  150.0 0:01.00 \(path)/Contents/MacOS/claude\n".utf8) })
        var read: [ProcessUse]?
        let done = expectation(description: "sample")
        sampler.sample { uses, _ in read = uses; done.fulfill() }
        wait(for: [done], timeout: 5)
        XCTAssertEqual(read, [ProcessUse(id: path, name: "Claude Code", percent: 150)])
    }
}

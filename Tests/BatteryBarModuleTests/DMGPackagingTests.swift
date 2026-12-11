import AppKit
import XCTest

/// Task 1.7 (Issue #267): the DMG's Finder background, layout template and
/// Applications link. Each test runs the real scripts on a copied fixture tree
/// with a synthetic app and deny-by-default fake tools: the owner's dist folder,
/// Finder, signing and the real build are never touched.
final class DMGPackagingTests: XCTestCase {
    private let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
    private var root = ""
    private var fakes: String { root + "/fakes" }
    private var tools: String { root + "/tools" }
    /// Present while the fake image is attached.
    private var mounted: Bool { FileManager.default.fileExists(atPath: fakes + "/mounted") }
    private var tree: String { root + "/tree" }
    private var temp: String { root + "/tmp" }
    private var volume: String { root + "/volume" }
    private var calls: [String] {
        ((try? String(contentsOfFile: fakes + "/calls.log", encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }
    private var staged: String { fakes + "/staged" }
    private var dmg: String { tree + "/dist/Haris-9.9.9.dmg" }

    override func setUpWithError() throws {
        root = NSTemporaryDirectory() + "DMGPackagingTests-" + UUID().uuidString
        let fm = FileManager.default
        for dir in [fakes, tools, tree, temp, volume, tree + "/scripts"] { try fm.createDirectory(atPath: dir, withIntermediateDirectories: true) }
        for file in ["make-dmg.sh", "EULA.txt", "Third-Party Notices.txt"] {
            try fm.copyItem(atPath: repo.path + "/" + file, toPath: tree + "/" + file)
        }
        let layout = repo.path + "/scripts/make-dmg-layout.sh"
        if fm.fileExists(atPath: layout) { try fm.copyItem(atPath: layout, toPath: tree + "/scripts/make-dmg-layout.sh") }
        let assets = repo.path + "/Resources/DMG"
        if fm.fileExists(atPath: assets) {
            try fm.createDirectory(atPath: tree + "/Resources", withIntermediateDirectories: true)
            try fm.copyItem(atPath: assets, toPath: tree + "/Resources/DMG")
        }
        // make-dmg.sh reads VERSION from build.sh; a real build must never run.
        try script(tree + "/build.sh", "VERSION=\"9.9.9\"\necho \"build.sh $*\" >> \"\(fakes)/calls.log\"\nexit 1")
        try synthesizeApp()

        // Deny by default: PATH holds only these fakes and a few plain file tools.
        // A denied tool records itself and fails, and tearDown reports it.
        for tool in ["codesign", "xcrun", "spctl", "swift", "security", "open", "tiffutil", "SetFile", "pkgbuild", "installer", "diskutil"] {
            try fake(tool, "echo \"DENIED \(tool) $*\" >> \"\(fakes)/calls.log\"\nexit 97")
        }
        for tool in ["sed", "mktemp", "rm", "mkdir", "ln", "cp", "mv", "du", "stat", "shasum", "cut", "dirname", "tail", "awk", "sleep", "cat"] {
            let system = ["/bin/", "/usr/bin/"].map { $0 + tool }.first { FileManager.default.isExecutableFile(atPath: $0) }
            try FileManager.default.createSymbolicLink(atPath: tools + "/" + tool, withDestinationPath: try XCTUnwrap(system, tool))
        }
        try fake("ditto", """
            echo "ditto $*" >> "\(fakes)/calls.log"
            for p in "$1" "$2"; do
              case "$p" in /*) full="$p" ;; *) full="$PWD/$p" ;; esac
              case "$full" in "\(root)"/*|/private"\(root)"/*) ;; *) exit 9 ;; esac
            done
            /bin/cp -RP "$1" "$2"
            """)
        try fake("hdiutil", """
            echo "hdiutil $*" >> "\(fakes)/calls.log"
            verb="$1"; shift
            case " ${HDIUTIL_ALLOW:-create verify} " in *" $verb "*) ;; *) echo "DENIED hdiutil $verb" >> "\(fakes)/calls.log"; exit 97 ;; esac
            [ "$HDIUTIL_FAIL" = "$verb" ] && exit 1
            case "$verb" in
            create)
              src=""; out=""; prev=""
              for a in "$@"; do [ "$prev" = "-srcfolder" ] && src="$a"; prev="$a"; out="$a"; done
              case "$out" in /*) full="$out" ;; *) full="$PWD/$out" ;; esac
              case "$full" in "\(root)"/*|/private"\(root)"/*) ;; *) exit 9 ;; esac
              if [ -n "$src" ]; then /bin/rm -rf "\(staged)"; /bin/cp -RP "$src" "\(staged)"; fi
              echo "synthetic image" > "$out" ;;
            detach) /bin/rm -f "\(fakes)/mounted" ;;
            attach)
              : > "\(fakes)/mounted"
              printf '/dev/disk99\\tGUID_partition_scheme\\t\\n/dev/disk99s1\\tApple_HFS\\t%s\\n' "\(volume)" ;;
            esac
            exit 0
            """)
        // The layout run's Finder step: write a template into the mounted volume, or fail.
        try fake("osascript", """
            echo "osascript $*" >> "\(fakes)/calls.log"
            [ -f "\(fakes)/mounted" ] || { echo "DENIED osascript without a mounted image" >> "\(fakes)/calls.log"; exit 97; }
            [ "$OSASCRIPT_FAIL" = 1 ] && exit 1
            printf 'synthetic layout' > "\(volume)/.DS_Store"
            exit 0
            """)
    }

    override func tearDownWithError() throws {
        XCTAssertEqual(calls.filter { $0.hasPrefix("DENIED") }, [], "No unexpected tool or subcommand ran")
        try? FileManager.default.removeItem(atPath: root)
    }

    // MARK: - Fixture helpers

    private func script(_ path: String, _ body: String) throws {
        try ("#!/bin/sh\n" + body + "\n").write(toFile: path, atomically: true, encoding: .utf8)
        chmod(path, 0o755)
    }
    private func fake(_ name: String, _ body: String) throws { try script(fakes + "/" + name, body) }

    private func synthesizeApp() throws {
        let macOS = tree + "/Haris.app/Contents/MacOS"
        try FileManager.default.createDirectory(atPath: macOS, withIntermediateDirectories: true)
        try Data((0..<4096).map { UInt8(truncatingIfNeeded: $0 &* 31) }).write(to: URL(fileURLWithPath: macOS + "/Haris"))
        try "<plist><dict/></plist>".write(toFile: tree + "/Haris.app/Contents/Info.plist", atomically: true, encoding: .utf8)
        chmod(macOS + "/Haris", 0o755)
    }

    private func run(_ script: String, _ arguments: [String], env: [String: String] = [:]) throws -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tree + "/" + script)
        process.arguments = arguments
        process.currentDirectoryURL = URL(fileURLWithPath: tree)
        var environment = ["PATH": fakes + ":" + tools, "HOME": root + "/home", "TMPDIR": temp + "/", "HARIS_LAYOUT_TMP": temp]
        // Only the one-time layout run may mount and eject an image.
        if script.hasSuffix("make-dmg-layout.sh") { environment["HDIUTIL_ALLOW"] = "create attach detach" }
        process.environment = environment.merging(env) { $1 }
        let pipe = Pipe()
        process.standardOutput = pipe; process.standardError = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    /// Every file under a folder with its bytes, so a copy can be compared exactly.
    private func contents(_ folder: String) throws -> [String: Data] {
        var result: [String: Data] = [:]
        let enumerator = try XCTUnwrap(FileManager.default.enumerator(atPath: folder))
        for case let path as String in enumerator {
            var isDirectory: ObjCBool = false
            FileManager.default.fileExists(atPath: folder + "/" + path, isDirectory: &isDirectory)
            if !isDirectory.boolValue { result[path] = try Data(contentsOf: URL(fileURLWithPath: folder + "/" + path)) }
        }
        return result
    }
    private func leftovers() -> [String] { (try? FileManager.default.contentsOfDirectory(atPath: temp)) ?? [] }

    // MARK: - Criteria 1 and 3: background, layout and documents inside the image

    func testDMGStagingContainsPortableBackgroundLayoutAndApplicationsLink() throws {
        let result = try run("make-dmg.sh", ["--prebuilt", "--notarized"])
        XCTAssertEqual(result.status, 0, result.output)
        let fm = FileManager.default
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: staged + "/Applications"), "/Applications",
                       "Applications is a link to the system folder")
        for document in ["READ ME FIRST.txt", "License Agreement.txt", "Third-Party Notices.txt", "Haris.app/Contents/Info.plist"] {
            XCTAssertTrue(fm.fileExists(atPath: staged + "/" + document), "The image holds \(document)")
        }
        let background = try Data(contentsOf: URL(fileURLWithPath: staged + "/.background/background.tiff"))
        XCTAssertEqual(background, try Data(contentsOf: repo.appendingPathComponent("Resources/DMG/background.tiff")),
                       "The committed background is staged inside the volume")
        let layout = try Data(contentsOf: URL(fileURLWithPath: staged + "/.DS_Store"))
        XCTAssertEqual(layout, try Data(contentsOf: repo.appendingPathComponent("Resources/DMG/DS_Store")),
                       "The committed Finder layout is staged at the volume root")
        XCTAssertTrue(calls.contains { $0.hasPrefix("hdiutil create") && $0.contains("-volname Haris ") },
                      "The layout's background reference resolves only on a volume named Haris")
        XCTAssertFalse(calls.contains { $0.hasPrefix("osascript") }, "Packaging never automates Finder")
    }

    func testCommittedLayoutAndBackgroundArePortable() throws {
        let layout = try Data(contentsOf: repo.appendingPathComponent("Resources/DMG/DS_Store"))
        XCTAssertGreaterThan(layout.count, 0)
        // Finder records the arranged image's path; the layout run keeps it in the shared /tmp.
        for needle in ["/Users/", NSHomeDirectory(), repo.path, "/var/folders", NSTemporaryDirectory()] {
            XCTAssertNil(layout.range(of: Data(needle.utf8)), "The layout never references \(needle)")
        }
        let image = try XCTUnwrap(NSImage(contentsOf: repo.appendingPathComponent("Resources/DMG/background.tiff")))
        let widths = Set(image.representations.map(\.pixelsWide))
        XCTAssertEqual(widths, [640, 1280], "One 1x and one Retina 2x representation")
        XCTAssertEqual(image.size, NSSize(width: 640, height: 400), "The window's point size")
        XCTAssertTrue(FileManager.default.fileExists(atPath: repo.path + "/scripts/make-dmg-background.swift"),
                      "The artwork is reproducible from a repository script")
    }

    // MARK: - Criteria 2 and 4: no install, no rebuild, README needs nothing

    func testPrebuiltPackagingPreservesAppBytesAndNeverInstalls() throws {
        let before = try contents(tree + "/Haris.app")
        let result = try run("make-dmg.sh", ["--prebuilt", "--notarized"])
        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertEqual(try contents(tree + "/Haris.app"), before, "The signed app is never changed")
        XCTAssertEqual(try contents(staged + "/Haris.app"), before, "The image holds the exact app")
        let steps = calls.map { $0.hasPrefix("hdiutil ") ? $0.split(separator: " ").prefix(2).joined(separator: " ") : String($0.split(separator: " ")[0]) }
        XCTAssertEqual(steps, ["ditto", "hdiutil create", "hdiutil verify"], "Only copying, then imaging and verifying: \(calls)")
        XCTAssertFalse(FileManager.default.fileExists(atPath: root + "/home"), "Nothing is written to the home folder")
    }

    func testReadmeOnlySkipsEveryPackagingEffect() throws {
        try? FileManager.default.removeItem(atPath: tree + "/Resources")
        for arguments in [["--readme-only"], ["--readme-only", "--notarized"]] {
            let result = try run("make-dmg.sh", arguments)
            XCTAssertEqual(result.status, 0, result.output)
            XCTAssertTrue(result.output.contains("Drag Haris.app onto the Applications folder"), result.output)
        }
        XCTAssertEqual(calls, [], "Printing the READ ME builds, mounts and copies nothing")
        XCTAssertEqual(leftovers(), [])
    }

    // MARK: - Criterion 5: failures are reported and cleaned up

    func testDMGFailureCleansOwnedResourcesAndReportsFailure() throws {
        let cases: [(String, () throws -> Void, [String: String])] = [
            ("missing background", { try? FileManager.default.removeItem(atPath: self.tree + "/Resources/DMG/background.tiff") }, [:]),
            ("missing layout", { try? FileManager.default.removeItem(atPath: self.tree + "/Resources/DMG/DS_Store") }, [:]),
            ("image creation fails", {}, ["HDIUTIL_FAIL": "create"]),
            ("verification fails", {}, ["HDIUTIL_FAIL": "verify"]),
        ]
        for (name, prepare, env) in cases {
            try tearDownWithError(); try setUpWithError()
            try prepare()
            let result = try run("make-dmg.sh", ["--prebuilt", "--notarized"], env: env)
            XCTAssertNotEqual(result.status, 0, "\(name): \(result.output)")
            XCTAssertFalse(result.output.contains("DMG: "), "\(name): no success line")
            XCTAssertFalse(FileManager.default.fileExists(atPath: dmg), "\(name): no finished-looking image is left in dist")
            XCTAssertEqual(leftovers(), [], "\(name): staging is removed")
        }
    }

    // MARK: - The one-time layout run (owner-approved Finder automation)

    func testLayoutScriptRefusesWithoutExplicitFinderConsent() throws {
        let result = try run("scripts/make-dmg-layout.sh", [])
        XCTAssertNotEqual(result.status, 0, result.output)
        XCTAssertTrue(result.output.contains("--control-finder"), "It says how to run it on purpose: \(result.output)")
        XCTAssertEqual(calls, [], "Nothing is mounted or automated without the explicit option")
    }

    func testLayoutScriptCapturesFinderTemplateAndAlwaysDetaches() throws {
        let result = try run("scripts/make-dmg-layout.sh", ["--control-finder"])
        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertEqual(try String(contentsOfFile: tree + "/Resources/DMG/DS_Store", encoding: .utf8), "synthetic layout",
                       "The layout Finder wrote on the mounted volume becomes the committed template")
        XCTAssertEqual(calls.filter { $0.hasPrefix("osascript") }.count, 1, "Finder is asked once")
        XCTAssertTrue(calls.contains { $0.hasPrefix("hdiutil attach") })
        XCTAssertTrue(calls.contains { $0.hasPrefix("hdiutil detach") }, "The image is ejected")
        XCTAssertFalse(mounted, "Nothing is left mounted")
        XCTAssertFalse(calls.contains { $0.hasPrefix("build.sh") || $0.hasPrefix("codesign") })
        XCTAssertEqual(leftovers(), [])

        // A Finder failure still ejects the image and keeps the old template.
        try "old template".write(toFile: tree + "/Resources/DMG/DS_Store", atomically: true, encoding: .utf8)
        try? FileManager.default.removeItem(atPath: fakes + "/calls.log")
        try? FileManager.default.removeItem(atPath: volume + "/.DS_Store")
        let failed = try run("scripts/make-dmg-layout.sh", ["--control-finder"], env: ["OSASCRIPT_FAIL": "1"])
        XCTAssertNotEqual(failed.status, 0, failed.output)
        XCTAssertTrue(calls.contains { $0.hasPrefix("hdiutil detach") }, "Ejected after a failure too")
        XCTAssertFalse(mounted, "Nothing is left mounted after a failure")
        XCTAssertEqual(try String(contentsOfFile: tree + "/Resources/DMG/DS_Store", encoding: .utf8), "old template")
        XCTAssertEqual(leftovers(), [])
    }

    func testLayoutRunThatCannotEjectFailsAndKeepsTheOldTemplate() throws {
        try FileManager.default.createDirectory(atPath: tree + "/Resources/DMG", withIntermediateDirectories: true)
        try "old template".write(toFile: tree + "/Resources/DMG/DS_Store", atomically: true, encoding: .utf8)
        let result = try run("scripts/make-dmg-layout.sh", ["--control-finder"], env: ["HDIUTIL_FAIL": "detach"])
        XCTAssertNotEqual(result.status, 0, result.output)
        XCTAssertFalse(result.output.contains("Wrote Resources/DMG/DS_Store"), "No success is claimed: \(result.output)")
        XCTAssertTrue(result.output.contains("still mounted"), "It says the image must be ejected: \(result.output)")
        XCTAssertEqual(try String(contentsOfFile: tree + "/Resources/DMG/DS_Store", encoding: .utf8), "old template",
                       "A template from an image that could not be ejected is not adopted")
    }
}

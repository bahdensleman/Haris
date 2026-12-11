import XCTest

/// 1.1.1 T2: Haris is linked against the real SDK, and a binary stamped with an
/// older one stops the build. The binaries here are tiny programs made in a
/// temporary folder, and build.sh runs from a copy there with a fake `swift`:
/// the real build, the installed Haris and the owner's files are never touched.
final class SDKStampTests: XCTestCase {
    private let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
    private var folder = ""
    /// What `xcrun --show-sdk-version` says on this Mac, e.g. "27.0".
    private var sdk = ""

    override func setUpWithError() throws {
        folder = NSTemporaryDirectory() + "SDKStampTests-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        let result = try run("/usr/bin/xcrun", ["--show-sdk-version"])
        sdk = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertFalse(sdk.isEmpty)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(atPath: folder) }

    private func run(_ executable: String, _ arguments: [String], path: String = "/usr/bin:/bin") throws -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.currentDirectoryURL = URL(fileURLWithPath: folder)
        process.environment = ["PATH": path, "HOME": folder, "TMPDIR": NSTemporaryDirectory()]
        let pipe = Pipe()
        process.standardOutput = pipe; process.standardError = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    /// A universal program linked now, so it carries this Mac's SDK.
    private func program(minimum: String = "13.0") throws -> String {
        let source = folder + "/main.c", binary = folder + "/program-\(minimum)"
        try "int main(void) { return 0; }\n".write(toFile: source, atomically: true, encoding: .utf8)
        let result = try run("/usr/bin/xcrun", ["clang", "-arch", "arm64", "-arch", "x86_64",
                                                "-mmacosx-version-min=\(minimum)", source, "-o", binary])
        XCTAssertEqual(result.status, 0, result.output)
        return binary
    }
    /// A copy of `binary` that says it was built with `old`, on every slice or on one.
    private func restamped(_ binary: String, sdk old: String, arch: String? = nil) throws -> String {
        let copy = binary + "-sdk\(old)-\(arch ?? "all")"
        let result = try run("/usr/bin/xcrun", (arch.map { ["vtool", "-arch", $0] } ?? ["vtool"])
                             + ["-set-build-version", "macos", "13.0", old, "-replace", "-output", copy, binary])
        XCTAssertEqual(result.status, 0, result.output)
        return copy
    }
    private func stampCheck(_ arguments: [String]) throws -> (status: Int32, output: String) {
        try run(repo.appendingPathComponent("scripts/check-sdk-stamp.sh").path, arguments)
    }
    private func errors(_ output: String) -> [String] {
        output.split(separator: "\n").map(String.init).filter { $0.hasPrefix("error:") }
    }

    // MARK: - Criterion 2: the guard

    func testAProgramLinkedAgainstThisMacsSDKPasses() throws {
        let result = try stampCheck([try program(), "13.0"])
        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertEqual(errors(result.output), [])
    }

    func testAnOlderSDKOnEverySliceIsRefused() throws {
        let result = try stampCheck([try restamped(try program(), sdk: "13.0"), "13.0"])
        XCTAssertNotEqual(result.status, 0, result.output)
        let errors = errors(result.output)
        for arch in ["arm64", "x86_64"] {
            XCTAssertTrue(errors.contains { $0.contains(arch) && $0.contains("13.0") && $0.contains(sdk) },
                          "\(arch) must be named with both SDKs: \(result.output)")
        }
    }

    func testOneOldSliceIsEnoughToRefuse() throws {
        let result = try stampCheck([try restamped(try program(), sdk: "13.0", arch: "x86_64"), "13.0"])
        XCTAssertNotEqual(result.status, 0, result.output)
        let errors = errors(result.output)
        XCTAssertTrue(errors.contains { $0.contains("x86_64") }, result.output)
        XCTAssertFalse(errors.contains { $0.contains("arm64") }, "arm64 carries the right SDK: \(result.output)")
    }

    func testADifferentMinimumIsRefused() throws {
        let result = try stampCheck([try program(minimum: "14.0"), "13.0"])
        XCTAssertNotEqual(result.status, 0, result.output)
        XCTAssertTrue(errors(result.output).contains { $0.contains("14.0") }, result.output)
    }

    func testAFileWithNoSlicesOrNoArgumentsIsRefused() throws {
        let text = folder + "/notes.txt"
        try "not a program\n".write(toFile: text, atomically: true, encoding: .utf8)
        for arguments in [[text, "13.0"], [folder + "/missing", "13.0"], [try program()], []] {
            let result = try stampCheck(arguments)
            XCTAssertNotEqual(result.status, 0, "\(arguments): \(result.output)")
        }
    }

    /// Codex r1: a current stamp for another platform must not hide an old macOS one.
    func testAnotherPlatformsStampDoesNotHideAnOldMacOSOne() throws {
        let two = folder + "/two-platforms"
        let result = try run("/usr/bin/xcrun", ["vtool", "-arch", "arm64",
                                                "-set-build-version", "maccatalyst", "13.0", sdk, "-tool", "ld", "1",
                                                "-set-build-version", "macos", "13.0", "13.0",
                                                "-replace", "-output", two, try program()])
        XCTAssertEqual(result.status, 0, result.output)
        let check = try stampCheck([two, "13.0"])
        XCTAssertNotEqual(check.status, 0, check.output)
        XCTAssertTrue(errors(check.output).contains { $0.contains("arm64") }, check.output)
    }

    /// A current stamp is still refused when it isn't macOS's.
    func testACurrentStampForAnotherPlatformIsRefused() throws {
        let other = folder + "/other-platform"
        let result = try run("/usr/bin/xcrun", ["vtool", "-arch", "arm64",
                                                "-set-build-version", "maccatalyst", "13.0", sdk, "-tool", "ld", "1",
                                                "-replace", "-output", other, try program()])
        XCTAssertEqual(result.status, 0, result.output)
        let check = try stampCheck([other, "13.0"])
        XCTAssertNotEqual(check.status, 0, check.output)
        XCTAssertTrue(errors(check.output).contains { $0.contains("arm64") && $0.contains("platform") }, check.output)
    }

    /// Codex r1: the guard reads otool's whole output, so a long listing after the
    /// stamp never breaks the pipe and fails a good program.
    func testALongLoadCommandListingStillPasses() throws {
        let fakes = folder + "/long-otool"
        try FileManager.default.createDirectory(atPath: fakes, withIntermediateDirectories: true)
        try "#!/bin/sh\n/usr/bin/otool \"$@\"\nyes 'Load command 99' | head -n 200000\n"
            .write(toFile: fakes + "/otool", atomically: true, encoding: .utf8)
        chmod(fakes + "/otool", 0o755)
        let result = try run(repo.appendingPathComponent("scripts/check-sdk-stamp.sh").path,
                             [try program(), "13.0"], path: fakes + ":/usr/bin:/bin")
        XCTAssertEqual(result.status, 0, result.output)
    }

    // MARK: - Criterion 3: build.sh stamps the real SDK and runs the guard

    /// A copy of build.sh with what it needs, a fake `swift` that "builds" `binary`,
    /// and fake signing tools. Returns the copy's folder and the log of fake calls.
    private func buildCopy(with binary: String) throws -> (app: String, fakes: String) {
        let app = folder + "/copy", fakes = folder + "/fakes", products = folder + "/products"
        let files = FileManager.default
        for directory in [app + "/scripts", app + "/Resources", fakes, products + "/Sparkle.framework/Versions/B"] {
            try files.createDirectory(atPath: directory, withIntermediateDirectories: true)
        }
        for file in ["build.sh", "scripts/check-sdk-stamp.sh", "Resources/Haris.icns", "Third-Party Notices.txt"] {
            try files.copyItem(atPath: repo.appendingPathComponent(file).path, toPath: app + "/" + file)
        }
        try files.copyItem(atPath: binary, toPath: products + "/BatteryBar")
        let log = fakes + "/calls.log"
        func fake(_ name: String, _ body: String) throws {
            try ("#!/bin/sh\necho \"\(name) $*\" >> \"\(log)\"\n" + body + "\n").write(toFile: fakes + "/" + name, atomically: true, encoding: .utf8)
            chmod(fakes + "/" + name, 0o755)
        }
        try fake("swift", "case \"$*\" in *--show-bin-path*) echo \"\(products)\";; esac")
        try fake("codesign", "")
        try fake("install_name_tool", "")
        return (app, fakes)
    }
    private func calls(_ fakes: String) -> [String] {
        ((try? String(contentsOfFile: fakes + "/calls.log", encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }

    func testBuildPassesThisMacsSDKToTheLinkerForBothSlices() throws {
        let (app, fakes) = try buildCopy(with: try program())
        let result = try run(app + "/build.sh", [], path: fakes + ":/usr/bin:/bin")
        XCTAssertEqual(result.status, 0, result.output)
        let flags = "--arch arm64 --arch x86_64 -Xlinker -platform_version -Xlinker macos -Xlinker 13.0 -Xlinker \(sdk)"
        XCTAssertTrue(calls(fakes).contains("swift build -c release \(flags)"), calls(fakes).joined(separator: "\n"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: app + "/Haris.app/Contents/MacOS/Haris"))
    }

    func testAnOlderSDKStopsTheBuildBeforeHarisAppIsMade() throws {
        let (app, fakes) = try buildCopy(with: try restamped(try program(), sdk: "13.0"))
        let result = try run(app + "/build.sh", [], path: fakes + ":/usr/bin:/bin")
        XCTAssertNotEqual(result.status, 0, result.output)
        XCTAssertFalse(errors(result.output).isEmpty, result.output)
        XCTAssertFalse(FileManager.default.fileExists(atPath: app + "/Haris.app"), "No app is assembled from an old-SDK binary")
        XCTAssertFalse(calls(fakes).contains { $0.hasPrefix("codesign") }, "Nothing is signed")
    }
}

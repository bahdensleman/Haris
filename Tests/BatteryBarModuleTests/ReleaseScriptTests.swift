import XCTest

/// Task 14: release.sh signs with the Developer ID certificate, notarizes and
/// staples. Its dry run is tested with fake tools on PATH: the owner's keychain,
/// Apple's servers and the real build are never touched.
final class ReleaseScriptTests: XCTestCase {
    private let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
    private var fakes = ""
    private var calls: String { (try? String(contentsOfFile: fakes + "/calls.log", encoding: .utf8)) ?? "" }

    /// A made-up identity: its name and team must never be printed.
    private let developerID = "  1) 0123456789ABCDEF0123456789ABCDEF01234567 \"Developer ID Application: Fake Person (FAKETEAM01)\""
    private let development = "  2) 89ABCDEF0123456789ABCDEF0123456789ABCDEF \"Apple Development: Fake Person (FAKEDEV001)\""

    override func setUpWithError() throws {
        fakes = NSTemporaryDirectory() + "ReleaseScriptTests-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: fakes, withIntermediateDirectories: true)
        // Every tool a release could run records its call and does nothing.
        for tool in ["codesign", "xcrun", "ditto", "hdiutil", "spctl", "swift", "lipo", "plutil"] {
            try fake(tool, "echo \"\(tool) $*\" >> \"\(fakes)/calls.log\"")
        }
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(atPath: fakes) }

    private func fake(_ name: String, _ body: String) throws {
        let path = fakes + "/" + name
        try ("#!/bin/sh\n" + body + "\n").write(toFile: path, atomically: true, encoding: .utf8)
        chmod(path, 0o755)
    }
    private func identities(_ lines: [String]) throws {
        try fake("security", "echo \"security $*\" >> \"\(fakes)/calls.log\"\ncat <<'IDS'\n" + (lines + ["     \(lines.count) valid identities found"]).joined(separator: "\n") + "\nIDS")
    }
    private func run(_ script: String, _ arguments: [String], env: [String: String] = [:]) throws -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = repo.appendingPathComponent(script)
        process.arguments = arguments
        process.currentDirectoryURL = repo
        process.environment = ["PATH": fakes + ":/usr/bin:/bin", "HOME": fakes].merging(env) { $1 }
        let pipe = Pipe()
        process.standardOutput = pipe; process.standardError = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }
    private func steps(_ output: String) -> [String] {
        output.split(separator: "\n").filter { $0.hasPrefix("+ ") }.map { String($0.dropFirst(2)) }
    }

    // MARK: - Criteria 1 and 2: sign, notarize and staple, in order

    func testADryRunListsEverySigningAndNotarizingStepInOrder() throws {
        try identities([development, developerID])
        let result = try run("release.sh", ["--dry-run"])
        XCTAssertEqual(result.status, 0, result.output)
        let hash = "0123456789ABCDEF0123456789ABCDEF01234567"
        let sparkle = "Haris.app/Contents/Frameworks/Sparkle.framework"
        let expected = [
            "./build.sh",
            // 1.1.1 T2: the app must carry the real SDK before anything is signed.
            "./scripts/check-sdk-stamp.sh Haris.app/Contents/MacOS/Haris 13.0",
            // Sales task 5: Sparkle's helpers first, inside out, then the app.
            "codesign --force --options runtime --timestamp --sign \(hash) \(sparkle)/Versions/B/Autoupdate",
            "codesign --force --options runtime --timestamp --sign \(hash) \(sparkle)/Versions/B/Updater.app",
            "codesign --force --options runtime --timestamp --sign \(hash) \(sparkle)",
            "codesign --force --options runtime --timestamp --sign \(hash) Haris.app",
            "codesign --verify --deep --strict --verbose=2 Haris.app",
            "ditto -c -k --keepParent Haris.app dist/Haris-notarize.zip",
            "xcrun notarytool submit dist/Haris-notarize.zip --keychain-profile BatteryBar --wait",
            "xcrun stapler staple Haris.app",
            // The update: the stapled app, signed with the owner's EdDSA key, and its appcast.
            "ditto -c -k --sequesterRsrc --keepParent Haris.app dist/Haris-2.0.0.zip",
            ".build/artifacts/sparkle/Sparkle/bin/sign_update dist/Haris-2.0.0.zip",
            "./make-appcast.sh 2.0.0 <signature> > dist/appcast.xml",
            "./make-dmg.sh --prebuilt --notarized",
            "codesign --force --timestamp --sign \(hash) dist/Haris-2.0.0.dmg",
            "xcrun notarytool submit dist/Haris-2.0.0.dmg --keychain-profile BatteryBar --wait",
            "xcrun stapler staple dist/Haris-2.0.0.dmg",
            "spctl --assess --type execute --verbose=2 Haris.app",
            "spctl --assess --type open --context context:primary-signature --verbose=2 dist/Haris-2.0.0.dmg",
            "shasum -a 256 dist/Haris-2.0.0.dmg",
        ]
        XCTAssertEqual(steps(result.output), expected)
        XCTAssertEqual(calls.split(separator: "\n").filter { !$0.hasPrefix("security ") }, [],
                       "A dry run only looks up the certificate; nothing is built, signed or sent")
    }

    func testAMistypedOptionNeverStartsARealRelease() throws {
        try identities([developerID])
        for arguments in [["--dryrun"], ["--help"], ["--dry-run", "extra"]] {
            let result = try run("release.sh", arguments)
            XCTAssertNotEqual(result.status, 0, "\(arguments)")
            XCTAssertTrue(result.output.contains("usage: ./release.sh [--dry-run]"), result.output)
            XCTAssertEqual(steps(result.output), [], "\(arguments)")
        }
        XCTAssertEqual(calls, "", "Refused before the keychain is even looked at")
    }

    /// Sales task 5: a local try's test feed or version must never ship.
    func testATestFeedOrVersionNeverReachesARelease() throws {
        try identities([developerID])
        for env in [["HARIS_FEED": "http://127.0.0.1:8000/appcast.xml"], ["HARIS_VERSION": "1.0.1"]] {
            let result = try run("release.sh", ["--dry-run"], env: env)
            XCTAssertNotEqual(result.status, 0, "\(env)")
            XCTAssertTrue(result.output.contains("only for local tries"), result.output)
            XCTAssertEqual(steps(result.output), [], "\(env)")
        }
        XCTAssertEqual(calls, "", "Refused before the keychain is even looked at")
    }

    // MARK: - Criterion 3: no secrets

    func testTheCertificatesNameAndTeamAreNeverPrinted() throws {
        try identities([developerID])
        let result = try run("release.sh", ["--dry-run"])
        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertFalse(result.output.contains("Fake Person"), result.output)
        XCTAssertFalse(result.output.contains("FAKETEAM01"), result.output)
    }

    func testNotarizationUsesOnlyTheSavedProfile() throws {
        let script = try String(contentsOf: repo.appendingPathComponent("release.sh"), encoding: .utf8)
        XCTAssertTrue(script.contains("--keychain-profile"))
        for flag in ["--apple-id", "--team-id", "--password", "--key-id", "--issuer"] {
            XCTAssertFalse(script.contains(flag), "release.sh never takes \(flag)")
        }
    }

    func testWithoutADeveloperIDCertificateNothingRunsAndTheOwnerIsToldWhatToDo() throws {
        try identities([development])
        let result = try run("release.sh", ["--dry-run"])
        XCTAssertNotEqual(result.status, 0)
        XCTAssertTrue(result.output.contains("Developer ID Application"), result.output)
        XCTAssertTrue(result.output.contains("Xcode"), result.output)
        XCTAssertEqual(steps(result.output), [])
        XCTAssertFalse(result.output.contains("Fake Person"), result.output)
    }

    // MARK: - The DMG's READ ME

    func testTheReadMePointsToSettingsForLaunchAtLogin() throws {
        for options in [["--readme-only"], ["--readme-only", "--notarized"]] {
            let result = try run("make-dmg.sh", options)
            XCTAssertEqual(result.status, 0, result.output)
            let sentences = result.output.components(separatedBy: ".")
            XCTAssertTrue(sentences.contains { $0.contains("Launch at Login") && $0.contains("Settings") },
                          "\(options): Launch at Login must point to Haris's Settings")
        }
        XCTAssertEqual(calls, "", "Printing the READ ME builds nothing")
    }

    func testTheReadMePointsToTheMenuBarPageForMenuBarItems() throws {
        for options in [["--readme-only"], ["--readme-only", "--notarized"]] {
            let result = try run("make-dmg.sh", options)
            XCTAssertEqual(result.status, 0, result.output)
            // Ignore line wrapping and quotation style, while keeping the page
            // and its card together in the same instruction.
            let flat = result.output.replacingOccurrences(of: "\"", with: "")
                .replacingOccurrences(of: "“", with: "").replacingOccurrences(of: "”", with: "")
                .split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
            XCTAssertTrue(flat.components(separatedBy: ".").contains {
                $0.contains("Menu Bar Items") && $0.contains("Menu Bar page")
            }, "\(options): Menu Bar Items must point to the Menu Bar page")
        }
        XCTAssertEqual(calls, "", "Printing the READ ME builds nothing")
    }

    func testTheReadMeNoLongerSendsUsersToTheMenuBarMenuForTheseControls() throws {
        for options in [["--readme-only"], ["--readme-only", "--notarized"]] {
            let result = try run("make-dmg.sh", options)
            XCTAssertEqual(result.status, 0, result.output)
            let flat = result.output.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ").lowercased()
            for outdated in ["click any haris item in the menu bar", "in the same menu", "menu-bar menu", "menu bar menu"] {
                XCTAssertFalse(flat.contains(outdated), "\(options): obsolete instruction: \(outdated)")
            }
        }
        XCTAssertEqual(calls, "", "Printing the READ ME builds nothing")
    }

    func testANotarizedDMGNoLongerExplainsHowToBypassGatekeeper() throws {
        let notarized = try run("make-dmg.sh", ["--readme-only", "--notarized"])
        XCTAssertEqual(notarized.status, 0, notarized.output)
        XCTAssertTrue(notarized.output.contains("INSTALL"), notarized.output)
        XCTAssertFalse(notarized.output.contains("not notarized"), notarized.output)
        XCTAssertFalse(notarized.output.contains("Open Anyway"), notarized.output)
        let unsigned = try run("make-dmg.sh", ["--readme-only"])
        XCTAssertTrue(unsigned.output.contains("Open Anyway"), "A dev DMG still explains the first launch")
        XCTAssertEqual(calls, "", "Printing the READ ME builds nothing")
    }
}

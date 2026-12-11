import CryptoKit
import XCTest

/// 1.1.1 T6: after the site deploys, scripts/check-published.sh compares what is
/// live with dist/ and verifies the update's signature. Here the "site" is a folder
/// served by a fake `curl`, and the key is made by the test: the network, the
/// owner's keys and the real dist/ are never touched.
final class PublishedCheckTests: XCTestCase {
    private let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
    private let version = "1.2.3"
    private var folder = "", app = "", site = "", fakes = ""
    private let key = Curve25519.Signing.PrivateKey()
    private var zip = Data()

    override func setUpWithError() throws {
        folder = NSTemporaryDirectory() + "PublishedCheckTests-" + UUID().uuidString
        app = folder + "/app"; site = folder + "/site"; fakes = folder + "/fakes"
        let files = FileManager.default
        for directory in [app + "/scripts", app + "/dist", site + "/download", site + "/releases", fakes] {
            try files.createDirectory(atPath: directory, withIntermediateDirectories: true)
        }
        for script in ["scripts/check-published.sh", "scripts/verify-eddsa.swift"] {
            try files.copyItem(atPath: repo.appendingPathComponent(script).path, toPath: app + "/" + script)
        }
        // Only the public key line of build.sh is read.
        try "PUBLIC_KEY=\"\(key.publicKey.rawRepresentation.base64EncodedString())\"\n"
            .write(toFile: app + "/build.sh", atomically: true, encoding: .utf8)
        // The release: dist/ and the live site start identical.
        let dmg = Data((0..<3_000).map { UInt8($0 % 251) })
        zip = Data((0..<2_000).map { UInt8($0 % 241) })
        for base in [app + "/dist", site + "/download"] {
            try dmg.write(to: URL(fileURLWithPath: base + "/Haris-\(version).dmg"))
            try zip.write(to: URL(fileURLWithPath: base + "/Haris-\(version).zip"))
        }
        try appcast(signature: try key.signature(for: zip).base64EncodedString(), length: zip.count)
        try "<!doctype html><h1>Haris \(version)</h1>\n".write(toFile: site + "/releases/\(version).html", atomically: true, encoding: .utf8)
        // `curl ... -o <file> <url>`: only haris.bysamra.com is served, from the site folder.
        try ("""
        #!/bin/sh
        out=""; url=""; previous=""
        for argument in "$@"; do
          [ "$previous" = "-o" ] && out="$argument"
          case "$argument" in http*) url="$argument";; esac
          previous="$argument"
        done
        echo "$url" >> "\(fakes)/calls.log"
        case "$url" in https://haris.bysamra.com/*) ;; *) exit 1;; esac
        file="\(site)/${url#https://haris.bysamra.com/}"
        [ -f "$file" ] || exit 22
        if [ -n "$out" ]; then cp "$file" "$out"; else cat "$file"; fi
        """ + "\n").write(toFile: fakes + "/curl", atomically: true, encoding: .utf8)
        chmod(fakes + "/curl", 0o755)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(atPath: folder) }

    /// The appcast as make-appcast.sh writes it, in dist/ and live.
    private func appcast(signature: String, length: Int) throws {
        let result = try run(repo.appendingPathComponent("make-appcast.sh").path,
                             [version, "sparkle:edSignature=\"\(signature)\" length=\"\(length)\""])
        XCTAssertEqual(result.status, 0, result.output)
        for path in [site + "/appcast.xml", app + "/dist/appcast.xml"] {
            try result.output.write(toFile: path, atomically: true, encoding: .utf8)
        }
    }
    /// Changes the live appcast, and dist/'s too when `everywhere`, so only the field check can refuse it.
    private func editAppcast(_ old: String, _ new: String, everywhere: Bool = false) throws {
        for path in [site + "/appcast.xml"] + (everywhere ? [app + "/dist/appcast.xml"] : []) {
            let text = try String(contentsOfFile: path, encoding: .utf8)
            XCTAssertEqual(text.components(separatedBy: old).count, 2, "one \(old) in \(path)")
            try text.replacingOccurrences(of: old, with: new).write(toFile: path, atomically: true, encoding: .utf8)
        }
    }
    private func run(_ executable: String, _ arguments: [String]) throws -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.currentDirectoryURL = URL(fileURLWithPath: folder)
        process.environment = ["PATH": fakes + ":/usr/bin:/bin", "HOME": folder, "TMPDIR": NSTemporaryDirectory()]
        let pipe = Pipe()
        process.standardOutput = pipe; process.standardError = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }
    private func check(_ arguments: [String]? = nil) throws -> (status: Int32, output: String) {
        try run(app + "/scripts/check-published.sh", arguments ?? [version])
    }
    private func errors(_ output: String) -> [String] {
        output.split(separator: "\n").map(String.init).filter { $0.hasPrefix("error:") }
    }
    private func assertRefused(_ mentioning: String, file: StaticString = #filePath, line: UInt = #line) throws {
        let result = try check()
        XCTAssertNotEqual(result.status, 0, result.output, file: file, line: line)
        XCTAssertTrue(errors(result.output).contains { $0.contains(mentioning) },
                      "an error should mention \(mentioning): \(result.output)", file: file, line: line)
    }

    func testAReleaseThatMatchesDistPasses() throws {
        let result = try check()
        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertEqual(errors(result.output), [])
        let calls = (try? String(contentsOfFile: fakes + "/calls.log", encoding: .utf8)) ?? ""
        for path in ["download/Haris-\(version).dmg", "download/Haris-\(version).zip", "appcast.xml", "releases/\(version).html"] {
            XCTAssertTrue(calls.contains("https://haris.bysamra.com/\(path)"), "\(path) is fetched from the live site: \(calls)")
        }
    }

    func testALiveFileThatDiffersFromDistIsRefused() throws {
        try Data("another dmg".utf8).write(to: URL(fileURLWithPath: site + "/download/Haris-\(version).dmg"))
        try assertRefused("Haris-\(version).dmg")
    }

    func testAMissingLiveFileIsRefused() throws {
        try FileManager.default.removeItem(atPath: site + "/download/Haris-\(version).zip")
        try assertRefused("Haris-\(version).zip")
    }

    func testASignatureFromAnotherKeyIsRefused() throws {
        try appcast(signature: try Curve25519.Signing.PrivateKey().signature(for: zip).base64EncodedString(), length: zip.count)
        try assertRefused("signature")
    }

    func testAMalformedSignatureIsRefused() throws {
        try appcast(signature: "QUJD", length: zip.count)
        try assertRefused("signature")
    }

    func testAWrongLengthIsRefused() throws {
        try editAppcast("length=\"\(zip.count)\"", "length=\"\(zip.count + 1)\"")
        try assertRefused("length")
    }

    func testAFeedForAnotherVersionIsRefused() throws {
        try editAppcast("<sparkle:version>\(version)</sparkle:version>", "<sparkle:version>1.2.2</sparkle:version>")
        try assertRefused(version)
    }

    func testAFeedThatShowsAnotherVersionOrDownloadsElsewhereIsRefused() throws {
        try editAppcast("<sparkle:shortVersionString>\(version)</sparkle:shortVersionString>",
                        "<sparkle:shortVersionString>1.2.2</sparkle:shortVersionString>")
        try assertRefused("1.2.2")
        try editAppcast("<sparkle:shortVersionString>1.2.2</sparkle:shortVersionString>",
                        "<sparkle:shortVersionString>\(version)</sparkle:shortVersionString>")
        try editAppcast("download/Haris-\(version).zip", "download/Haris-old.zip")
        try assertRefused("Haris-old.zip")
    }

    /// Codex r1: the appcast is compared with dist/ too.
    func testALiveAppcastThatDiffersFromDistIsRefused() throws {
        try editAppcast("<title>Haris</title>", "<title>Haris!</title>")
        try assertRefused("appcast.xml")
        try FileManager.default.removeItem(atPath: app + "/dist/appcast.xml")
        try assertRefused("dist/appcast.xml")
    }

    /// Codex r1: Sparkle reads only its own namespace, under /rss/channel/item.
    func testFieldsSparkleWouldIgnoreAreRefused() throws {
        let link = "https://haris.bysamra.com/releases/\(version).html"
        try editAppcast("<sparkle:releaseNotesLink>\(link)</sparkle:releaseNotesLink>",
                        "<releaseNotesLink>\(link)</releaseNotesLink>", everywhere: true)
        try assertRefused("notes")
        try appcast(signature: try key.signature(for: zip).base64EncodedString(), length: zip.count)
        try editAppcast("sparkle:edSignature=", "edSignature=", everywhere: true)
        try assertRefused("signature")
        try appcast(signature: try key.signature(for: zip).base64EncodedString(), length: zip.count)
        try editAppcast("<item>", "<extra><item>", everywhere: true)
        try editAppcast("</item>", "</item></extra>", everywhere: true)
        try assertRefused(version)
    }

    /// Codex r1: 1.2.30's page doesn't name 1.2.3.
    func testANotesPageForALongerVersionIsRefused() throws {
        try "<!doctype html><h1>Haris \(version)0</h1>\n".write(toFile: site + "/releases/\(version).html", atomically: true, encoding: .utf8)
        try assertRefused("notes")
    }

    func testAMissingOrWrongNotesPageIsRefused() throws {
        try FileManager.default.removeItem(atPath: site + "/releases/\(version).html")
        try assertRefused("notes")
        try "<!doctype html><h1>Haris 1.2.2</h1>\n".write(toFile: site + "/releases/\(version).html", atomically: true, encoding: .utf8)
        try assertRefused("notes")
    }

    func testAFeedWithoutANotesLinkIsRefused() throws {
        try editAppcast("<sparkle:releaseNotesLink>https://haris.bysamra.com/releases/\(version).html</sparkle:releaseNotesLink>", "")
        try assertRefused("notes")
    }

    func testOnlyAPlainVersionIsAccepted() throws {
        for arguments in [[], ["1.2.3<"], ["1.2.3", "extra"], ["1.2.3/../x"]] {
            let result = try check(arguments)
            XCTAssertNotEqual(result.status, 0, "\(arguments)")
            XCTAssertFalse(FileManager.default.fileExists(atPath: fakes + "/calls.log"), "Nothing is fetched for \(arguments)")
        }
    }
}

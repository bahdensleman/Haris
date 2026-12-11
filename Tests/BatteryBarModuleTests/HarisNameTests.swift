import XCTest
import AppKit
@testable import BatteryBar
import BatteryBarPlatform

/// Sales task 1: the app is called Haris everywhere a person sees it. It starts clean,
/// keeping its own data folder and key apart from BatteryBar's, which it never reads,
/// moves or deletes. Nothing here touches real data, the Keychain or the built app.
final class HarisNameTests: XCTestCase {
    private let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()

    // MARK: - Criterion 1: no user-facing text still says BatteryBar

    /// Internal names nobody sees: module names, and the preference keys inside Haris's own settings domain.
    private static let internalNames = ["BatteryBarCore", "BatteryBarPlatform", "BatteryBar.preferences."]

    /// Every string literal in Swift source with the line it starts on: single-line, multi-line and raw
    /// strings, with each interpolation's code scanned too (so literals nested inside it are found).
    /// Comments are skipped. An interpolation is kept in the outer text as `\(…)`.
    static func literals(in source: String) -> [(line: Int, text: String)] {
        enum Frame { case code(parens: Int), string(multi: Bool, hashes: Int, text: String, line: Int) }
        let c = Array(source)
        func at(_ k: Int) -> Character? { k < c.count ? c[k] : nil }
        func hashes(from k: Int, upTo limit: Int) -> Int { var n = 0; while n < limit, at(k + n) == "#" { n += 1 }; return n }
        var stack: [Frame] = [.code(parens: 0)], found: [(line: Int, text: String)] = []
        var i = 0, line = 1
        while i < c.count {
            let ch = c[i]
            switch stack[stack.count - 1] {
            case .code(let parens):
                if ch == "\n" { line += 1; i += 1 }
                else if ch == "/", at(i + 1) == "/" { while i < c.count, c[i] != "\n" { i += 1 } }
                else if ch == "/", at(i + 1) == "*" {
                    i += 2
                    while i < c.count, !(c[i] == "*" && at(i + 1) == "/") { if c[i] == "\n" { line += 1 }; i += 1 }
                    i += 2
                } else if ch == "#" || ch == "\"" {
                    let h = hashes(from: i, upTo: .max)
                    guard at(i + h) == "\"" else { i += h; continue }
                    let multi = at(i + h + 1) == "\"" && at(i + h + 2) == "\""
                    stack.append(.string(multi: multi, hashes: h, text: "", line: line))
                    i += h + (multi ? 3 : 1)
                } else if ch == "(" { stack[stack.count - 1] = .code(parens: parens + 1); i += 1 }
                else if ch == ")" {
                    if parens == 0, stack.count > 1 { stack.removeLast() } else { stack[stack.count - 1] = .code(parens: max(0, parens - 1)) }
                    i += 1
                } else { i += 1 }
            case .string(let multi, let h, var text, let start):
                let quotes = multi ? 3 : 1
                if ch == "\"", (0..<quotes).allSatisfy({ at(i + $0) == "\"" }), hashes(from: i + quotes, upTo: h) == h {
                    found.append((start, text)); stack.removeLast(); i += quotes + h; continue
                }
                if ch == "\\", hashes(from: i + 1, upTo: h) == h {
                    let next = i + 1 + h
                    if at(next) == "(" {
                        stack[stack.count - 1] = .string(multi: multi, hashes: h, text: text + "\\(…)", line: start)
                        stack.append(.code(parens: 0)); i = next + 1; continue
                    }
                    text.append(ch)
                    if let escaped = at(next) { text.append(escaped); if escaped == "\n" { line += 1 } }
                    stack[stack.count - 1] = .string(multi: multi, hashes: h, text: text, line: start); i = next + 1; continue
                }
                if ch == "\n" { line += 1 }
                text.append(ch)
                stack[stack.count - 1] = .string(multi: multi, hashes: h, text: text, line: start); i += 1
            }
        }
        return found
    }

    private static func saysBatteryBar(_ text: String) -> Bool {
        var rest = text
        for name in internalNames { rest = rest.replacingOccurrences(of: name, with: "") }
        return rest.contains("BatteryBar")
    }

    func testTheGuardFindsTheOldNameInEveryKindOfLiteral() {
        let sample = #"""
        let a = "Open \(flag ? "BatteryBar" : "Haris")"
        let b = """
            You are the assistant inside BatteryBar, \
            a menu bar app.
            """
        let c = #"raw BatteryBar \(x)"#
        let d = "nested \(f("x", g("BatteryBar")))"
        // a comment about BatteryBar is not text anyone sees
        /* nor is "BatteryBar" in a block comment */
        let e = "BatteryBarCore.Monitoring", f = "BatteryBar.preferences.v1", g = #selector(openBatteryBar)
        """#
        let hits = Self.literals(in: sample).filter { Self.saysBatteryBar($0.text) }.map(\.line)
        XCTAssertEqual(hits, [1, 2, 6, 7], "found: \(Self.literals(in: sample))")
    }

    func testNoTextInTheAppStillSaysBatteryBar() throws {
        let sources = repo.appendingPathComponent("Sources")
        let files = FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil)!
            .compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" }
        XCTAssertGreaterThan(files.count, 50, "the scan must see the whole app")
        var found: [String] = [], count = 0
        for file in files {
            let all = Self.literals(in: try String(contentsOf: file, encoding: .utf8))
            count += all.count
            found += all.filter { Self.saysBatteryBar($0.text) }.map { "\(file.lastPathComponent):\($0.line) \($0.text)" }
        }
        XCTAssertGreaterThan(count, 1_000, "the scan must see the app's text")
        XCTAssertEqual(found, [], "user-facing text still says BatteryBar")
    }

    // MARK: - Criterion 2: bundle identity and icon

    func testTheAppBundleIsNamedHarisWithItsOwnIdentifier() throws {
        let build = try String(contentsOf: repo.appendingPathComponent("build.sh"), encoding: .utf8)
        for (key, value) in [("CFBundleName", "Haris"), ("CFBundleDisplayName", "Haris"),
                             ("CFBundleIdentifier", "com.bysamra.Haris"), ("CFBundleExecutable", "Haris"),
                             ("CFBundleIconFile", "Haris")] {
            XCTAssertTrue(build.contains("<key>\(key)</key><string>\(value)</string>"), "\(key) should be \(value)")
        }
        XCTAssertTrue(build.contains(#"APP="Haris.app""#))
        XCTAssertTrue(build.contains("cp Resources/Haris.icns"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: repo.appendingPathComponent("Resources/Haris.icns").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: repo.appendingPathComponent("Resources/BatteryBar.icns").path))
    }

    func testTheSidebarMarkIsAGreenShieldNotABattery() throws {
        // Owner chose mark A: a green shield with a pulse, no tile. A battery glyph is wider than tall;
        // a shield is taller than wide.
        for appearance in [NSAppearance.Name.darkAqua, .aqua] {
            let view = SidebarBrandView(frame: NSRect(x: 0, y: 0, width: 180, height: 32))
            view.appearance = NSAppearance(named: appearance)
            let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            var minX = Int.max, maxX = -1, minY = Int.max, maxY = -1
            for y in 0..<bitmap.pixelsHigh {
                for x in 0..<bitmap.pixelsWide where x * Int(view.bounds.width) / bitmap.pixelsWide < 36 {
                    guard let c = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB), c.alphaComponent > 0.5,
                          c.greenComponent > 0.45, c.greenComponent > c.redComponent + 0.15,
                          c.greenComponent > c.blueComponent else { continue }
                    minX = min(minX, x); maxX = max(maxX, x); minY = min(minY, y); maxY = max(maxY, y)
                }
            }
            XCTAssertGreaterThanOrEqual(maxX, 0, "\(appearance): the mark is green")
            XCTAssertGreaterThan(maxY - minY, maxX - minX, "\(appearance): the mark is taller than wide, like a shield")
        }
    }

    func testTheDiskImageReadMeSaysHaris() throws {
        // The volume name is what Finder shows when the DMG is opened.
        let script = try String(contentsOf: repo.appendingPathComponent("make-dmg.sh"), encoding: .utf8)
        XCTAssertTrue(script.contains("hdiutil create -volname Haris "), "the DMG volume should be named Haris")
        for options in [["--readme-only", "--notarized"], ["--readme-only"]] {
            let process = Process()
            process.executableURL = repo.appendingPathComponent("make-dmg.sh")
            process.arguments = options
            process.currentDirectoryURL = repo
            let pipe = Pipe()
            process.standardOutput = pipe; process.standardError = pipe
            try process.run()
            let text = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, 0, text)
            XCTAssertTrue(text.contains("Haris.app"), text)
            XCTAssertFalse(text.contains("BatteryBar"), text)
        }
    }

    // MARK: - Criterion 4: a clean start, apart from BatteryBar's data

    func testDataFilesLiveInHarisOwnFolder() {
        XCTAssertTrue(TrashFile.live.url.path.hasSuffix("Library/Application Support/Haris/trash.json"))
        XCTAssertTrue(ReportsFile.live.url.path.hasSuffix("Library/Application Support/Haris/reports-history.json"))
    }
}

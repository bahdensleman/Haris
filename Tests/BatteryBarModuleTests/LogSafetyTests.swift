import XCTest

/// SC-009 diagnostics: NSLog's first argument is a format string. Text put into
/// it (an error, a name) would be read as format directives, so every log line
/// passes its text as an argument to a fixed format instead.
final class LogSafetyTests: XCTestCase {
    func testNoLogPutsTextIntoItsFormatString() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources")
        let files = try XCTUnwrap(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
            .compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" }
        XCTAssertGreaterThan(files.count, 50, "All of Sources is read")
        var unsafe: [String] = []
        for file in files {
            let lines = try String(contentsOf: file, encoding: .utf8).components(separatedBy: "\n")
            for (index, line) in lines.enumerated() {
                guard let call = line.range(of: "NSLog(\"") else { continue }
                let format = line[call.upperBound...].prefix { $0 != "\"" }
                if format.contains("\\(") { unsafe.append("\(file.lastPathComponent):\(index + 1)") }
            }
        }
        XCTAssertEqual(unsafe, [], "Log lines with text in their format string")
    }
}

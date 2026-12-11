import XCTest

/// Sales task 3: freed memory goes back to macOS. Without this setting, macOS keeps
/// freed large blocks for reuse: on the owner's Mac a released 2-million-file scan
/// still counted 514 MB, and a scan's peak doubled. The setting is read when macOS
/// launches the app, so it lives in the bundle's Info.plist. Nothing here builds
/// or runs the app.
final class AppMemorySettingTests: XCTestCase {
    private let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()

    /// The Info.plist that build.sh writes, read as macOS reads it.
    private func infoPlist() throws -> [String: Any] {
        let build = try String(contentsOf: repo.appendingPathComponent("build.sh"), encoding: .utf8)
        let start = try XCTUnwrap(build.range(of: "<<PLIST\n"))
        let end = try XCTUnwrap(build.range(of: "\nPLIST\n", range: start.upperBound..<build.endIndex))
        let text = build[start.upperBound..<end.lowerBound].replacingOccurrences(of: "$VERSION", with: "1.0.0")
        let plist = try PropertyListSerialization.propertyList(from: Data(text.utf8), format: nil)
        return try XCTUnwrap(plist as? [String: Any])
    }

    func testTheAppAsksMacOSNotToKeepFreedLargeBlocks() throws {
        let environment = try XCTUnwrap(try infoPlist()["LSEnvironment"] as? [String: String],
                                        "macOS sets the app's environment from LSEnvironment")
        XCTAssertEqual(environment["MallocLargeCache"], "0")
        XCTAssertEqual(environment.count, 1, "Nothing else is changed in the app's environment")
    }

    func testTheRestOfTheInfoPlistIsUnchanged() throws {
        let info = try infoPlist()
        XCTAssertEqual(info["CFBundleIdentifier"] as? String, "com.bysamra.Haris")
        XCTAssertEqual(info["CFBundleVersion"] as? String, "1.0.0")
        XCTAssertEqual(info["LSUIElement"] as? Bool, true)
    }
}

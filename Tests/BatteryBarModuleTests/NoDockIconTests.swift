import XCTest
import BatteryBarCore
@testable import BatteryBar

/// SC-008, no Dock icon: build.sh's Info.plist template marks the app as an
/// agent, and the window asks for the accessory policy once across reopening.
/// The installed app itself is checked by hand (owner checklist).
final class NoDockIconTests: XCTestCase {
    private func builtInfo() throws -> [String: Any] {
        let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("build.sh")
        let text = try String(contentsOf: script, encoding: .utf8)
        let start = try XCTUnwrap(text.range(of: "<<PLIST\n")), end = try XCTUnwrap(text.range(of: "\nPLIST\n"))
        let plist = text[start.upperBound..<end.lowerBound].replacingOccurrences(of: "$VERSION", with: "1.0")
        let parsed = try PropertyListSerialization.propertyList(from: Data(plist.utf8), format: nil)
        return try XCTUnwrap(parsed as? [String: Any])
    }

    func testTheBuildScriptsInfoPlistTemplateMarksAnAgentApp() throws {
        XCTAssertEqual(try builtInfo()["LSUIElement"] as? Bool, true)
    }

    func testTheAccessoryPolicyIsAskedForOnceAcrossReopening() {
        var policies: [String] = []
        let controller = MainWindowController.compose(
            host: .init(configureAccessory: { policies.append("accessory") }, createWindow: { _ in },
                        showAndActivate: {}, hideWindow: {}),
            makeContent: WindowNavigationShell.defaultContent, externalTaskSnapshot: {
                WindowTaskSnapshot(taskID: nil, statusText: "", canStop: false) },
            requestStop: { _ in }, deliverOnMain: { $0() })
        controller.launch(.manual)
        controller.close()
        controller.open()
        XCTAssertEqual(policies, ["accessory"], "Asked for once")
    }
}

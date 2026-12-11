import XCTest
import AppKit
import BatteryBarCore
import BatteryBarPlatform
@testable import BatteryBar

/// T035 Launch at Login, checked on the one shared state every page binds to.
/// The pages' own switches are checked in SettingsPageTests and TopbarPageTests.
/// A fake login service stands in for the system; the owner's login items are never touched.
final class LoginLaunchTests: XCTestCase {
    private final class FakeLoginService: LoginService {
        var state = LoginLaunchState.disabled
        var calls: [String] = []
        var failure: String?
        func register() throws { calls.append("register"); try fail(); state = .enabled }
        func unregister() throws { calls.append("unregister"); try fail(); state = .disabled }
        func openApprovalSettings() { calls.append("openApproval") }
        private func fail() throws {
            guard let failure else { return }
            throw NSError(domain: "FakeLoginService", code: 1, userInfo: [NSLocalizedDescriptionKey: failure])
        }
    }

    private static let installed = URL(fileURLWithPath: "/Applications/Haris.app")

    /// Two followers stand in for two pages showing the same state.
    private final class Fixture {
        let service = FakeLoginService()
        let login: LoginLaunchController
        var first: [NSControl.StateValue] = []
        var second: [NSControl.StateValue] = []
        init(state: LoginLaunchState = .disabled, bundle: URL = LoginLaunchTests.installed) {
            service.state = state
            login = LoginLaunchController(service: service, bundleURL: bundle)
            login.observe { [unowned self] in first.append($0.menuState) }
            login.observe { [unowned self] in second.append($0.menuState) }
        }
        var shown: [NSControl.StateValue?] { [first.last, second.last] }
    }

    // Criterion 1: one state, followed everywhere and re-read on request.
    func testEveryFollowerShowsOneSharedStateAndFollowsAnyChange() {
        let f = Fixture()
        XCTAssertEqual(f.shown, [.off, .off], "Every follower starts from the real state")
        XCTAssertEqual(f.login.toggle(), .changed)
        XCTAssertEqual(f.service.calls, ["register"])
        XCTAssertEqual(f.shown, [.on, .on], "A change reaches every follower")
        XCTAssertEqual(f.login.toggle(), .changed)
        XCTAssertEqual(f.service.calls, ["register", "unregister"])
        XCTAssertEqual(f.shown, [.off, .off])
        f.service.state = .requiresApproval
        f.login.refresh()
        XCTAssertEqual(f.shown, [.mixed, .mixed], "Re-reading shows the system state everywhere")
    }

    // Criterion 3: an uninstalled copy asks for installation and never registers.
    func testUninstalledCopyAsksForInstallationAndNeverRegisters() {
        let outside = ["/Users/someone/Projects/BatteryBar/.build/release/Haris.app",
                       "/Applications/../private/tmp/Haris.app",
                       "/ApplicationsCopy/Haris.app"]
        for path in outside {
            let url = URL(fileURLWithPath: path)
            XCTAssertFalse(LoginLaunchController.isInstalledCopy(url), path)
            let f = Fixture(bundle: url)
            XCTAssertEqual(f.login.toggle(), .needsInstallation, path)
            XCTAssertEqual(f.service.calls, [], "\(path) must never be registered")
            XCTAssertEqual(f.shown, [.off, .off], "Nothing changed for \(path)")
        }
        XCTAssertTrue(LoginLaunchController.isInstalledCopy(Self.installed))
        XCTAssertTrue(LoginLaunchController.isInstalledCopy(URL(fileURLWithPath: "/Applications/Utilities/../Haris.app")))

        // Turning it off is always allowed, even from an uninstalled copy.
        let f = Fixture(state: .enabled, bundle: URL(fileURLWithPath: outside[0]))
        XCTAssertEqual(f.login.toggle(), .changed)
        XCTAssertEqual(f.service.calls, ["unregister"])
        XCTAssertEqual(f.shown, [.off, .off], "Disabled from an uninstalled copy")
    }

    // Criterion 4: only an explicit toggle changes the state.
    func testFollowingAndReReadingNeverRegister() {
        for state in [LoginLaunchState.disabled, .requiresApproval] {
            let f = Fixture(state: state)
            f.login.refresh(); f.login.refresh()
            XCTAssertEqual(f.service.calls, [], "No register or settings call without a toggle (\(state))")
            XCTAssertEqual(f.shown, Array(repeating: state == .disabled ? .off : .mixed, count: 2),
                           "State is only shown, never changed (\(state))")
        }
    }

    // Criterion 5: a refused change keeps the real state; approval opens System Settings.
    func testRefusedChangeKeepsTheRealStateAndApprovalOpensSettings() {
        let f = Fixture()
        f.service.failure = "Operation not permitted"
        XCTAssertEqual(f.login.toggle(), .failed("Operation not permitted"), "The refusal is reported with its reason")
        XCTAssertEqual(f.shown, [.off, .off], "A refused register keeps showing the real state")

        f.service.failure = nil
        XCTAssertEqual(f.login.toggle(), .changed, "Retry after the failure works")
        XCTAssertEqual(f.shown, [.on, .on])
        f.service.failure = "Unregister refused"
        XCTAssertEqual(f.login.toggle(), .failed("Unregister refused"))
        XCTAssertEqual(f.shown, [.on, .on], "A refused unregister keeps showing the real state")

        f.service.failure = nil
        f.service.state = .requiresApproval
        f.login.refresh()
        f.service.calls = []
        XCTAssertEqual(f.login.toggle(), .openedApproval)
        XCTAssertEqual(f.login.toggle(), .openedApproval)
        XCTAssertEqual(f.service.calls, ["openApproval", "openApproval"], "Approval opens System Settings, never registers")
        XCTAssertEqual(f.shown, [.mixed, .mixed], "Waiting for approval is shown everywhere")
    }

    func testARemovedFollowerStopsFollowing() {
        let f = Fixture()
        var removed: [NSControl.StateValue] = []
        let token = f.login.observe { removed.append($0.menuState) }
        f.login.removeObserver(token)
        _ = f.login.toggle()
        XCTAssertEqual(removed, [.off], "A removed follower no longer follows the shared state")
        XCTAssertEqual(f.shown, [.on, .on])
    }
}

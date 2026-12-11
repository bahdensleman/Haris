import XCTest
import UserNotifications
import BatteryBarCore
@testable import BatteryBarPlatform

/// Alert platform adapters. The notification center is never touched here, and
/// settings use a throwaway defaults suite, never the owner's.
final class AlertAdapterTests: XCTestCase {
    func testPermissionStatusesMap() {
        XCTAssertEqual(NotificationPermission(UNAuthorizationStatus.notDetermined), .notDetermined)
        XCTAssertEqual(NotificationPermission(UNAuthorizationStatus.denied), .denied)
        XCTAssertEqual(NotificationPermission(UNAuthorizationStatus.authorized), .authorized)
        XCTAssertEqual(NotificationPermission(UNAuthorizationStatus.provisional), .authorized,
                       "Quiet delivery still delivers")
    }

    func testOutsideAnInstalledAppNotificationsAreUnavailable() {
        let copies: [(URL, String?)] = [
            (URL(fileURLWithPath: "/tmp/BatteryBar-test/BatteryBar"), "local.test.BatteryBar"),
            (URL(fileURLWithPath: "/tmp/BatteryBar-test/BatteryBar.app"), nil),
        ]
        for (url, identifier) in copies {
            let service = SystemNotificationService(bundleURL: url, bundleIdentifier: identifier)
            var current: [NotificationPermission] = [], requested: [NotificationPermission] = []
            var posted: [NotificationPostResult] = []
            service.permission { current.append($0) }
            service.requestPermission { requested.append($0) }
            service.post(identifier: "test", title: "Test", body: "Nothing is posted") { posted.append($0) }
            XCTAssertEqual(current, [.unavailable], url.path)
            XCTAssertEqual(requested, [.unavailable], url.path)
            XCTAssertEqual(posted, [.notPermitted(.unavailable)], url.path)
        }
    }

    func testAlertSettingsRoundTripInAnIsolatedSuite() throws {
        let suite = "local.test.BatteryBar.alerts.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let adapter = AlertSettingsDefaultsAdapter(defaults: defaults)
        XCTAssertNil(try adapter.load())
        let bytes = Data(#"{"version":1}"#.utf8)
        try adapter.save(bytes)
        XCTAssertEqual(try adapter.load(), bytes)
        XCTAssertEqual(defaults.data(forKey: AlertSettingsDefaultsAdapter.key), bytes)
        XCTAssertEqual(try AlertSettingsDefaultsAdapter(defaults: defaults).load(), bytes, "A new adapter reads the saved value")
    }
}

import Foundation
import UserNotifications
import BatteryBarCore

/// The only path to macOS notifications. Tests inject a fake.
public protocol NotificationService: AnyObject {
    /// Current permission, delivered on the main thread.
    func permission(_ done: @escaping (NotificationPermission) -> Void)
    /// Asks macOS once; delivered on the main thread.
    func requestPermission(_ done: @escaping (NotificationPermission) -> Void)
    /// Reports on the main thread whether macOS accepted the notification.
    func post(identifier: String, title: String, body: String, completion: @escaping (NotificationPostResult) -> Void)
}

public enum NotificationPostResult: Equatable { case sent, notPermitted(NotificationPermission), failed }

public extension NotificationPermission {
    init(_ status: UNAuthorizationStatus) {
        switch status {
        case .notDetermined: self = .notDetermined
        case .authorized, .provisional: self = .authorized
        case .denied: self = .denied
        @unknown default: self = .denied
        }
    }
}

/// UNUserNotificationCenter only works inside an installed .app bundle; any
/// other copy reports `unavailable` and never touches the notification center.
public final class SystemNotificationService: NSObject, NotificationService, UNUserNotificationCenterDelegate {
    private let center: UNUserNotificationCenter?

    public init(bundleURL: URL = Bundle.main.bundleURL, bundleIdentifier: String? = Bundle.main.bundleIdentifier) {
        center = bundleURL.pathExtension == "app" && bundleIdentifier != nil ? .current() : nil
        super.init()
        center?.delegate = self
    }
    private static func onMain(_ done: @escaping (NotificationPermission) -> Void, _ value: NotificationPermission) {
        if Thread.isMainThread { done(value) } else { DispatchQueue.main.async { done(value) } }
    }
    public func permission(_ done: @escaping (NotificationPermission) -> Void) {
        guard let center else { return done(.unavailable) }
        center.getNotificationSettings { settings in
            Self.onMain(done, NotificationPermission(settings.authorizationStatus))
        }
    }
    public func requestPermission(_ done: @escaping (NotificationPermission) -> Void) {
        guard let center else { return done(.unavailable) }
        center.requestAuthorization(options: [.alert, .sound]) { _, _ in
            center.getNotificationSettings { settings in
                Self.onMain(done, NotificationPermission(settings.authorizationStatus))
            }
        }
    }
    /// A newer alert of the same kind replaces the older one in Notification Center.
    /// Permission is checked at sending time, so a change in System Settings is noticed.
    public func post(identifier: String, title: String, body: String, completion: @escaping (NotificationPostResult) -> Void) {
        let finish: (NotificationPostResult) -> Void = { result in
            if Thread.isMainThread { completion(result) } else { DispatchQueue.main.async { completion(result) } }
        }
        guard let center else { return finish(.notPermitted(.unavailable)) }
        center.getNotificationSettings { settings in
            let permission = NotificationPermission(settings.authorizationStatus)
            guard permission == .authorized else { return finish(.notPermitted(permission)) }
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            content.sound = .default
            center.add(UNNotificationRequest(identifier: identifier, content: content, trigger: nil)) { error in
                if let error { NSLog("Haris: alert notification failed: %@", error.localizedDescription) }
                finish(error == nil ? .sent : .failed)
            }
        }
    }
    /// Show alerts even while BatteryBar's window is in front.
    public func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                       withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .list, .sound])
    }
}

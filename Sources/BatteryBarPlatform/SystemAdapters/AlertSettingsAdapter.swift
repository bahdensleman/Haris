import Foundation
import BatteryBarCore

/// Alert settings saved as one value in the app's own defaults domain.
public final class AlertSettingsDefaultsAdapter: AlertSettingsPersistence {
    public static let key = "alerts.v1"
    private let defaults: UserDefaults
    public init(defaults: UserDefaults) { self.defaults = defaults }
    public func load() throws -> Data? { defaults.data(forKey: Self.key) }
    public func save(_ data: Data) throws { defaults.set(data, forKey: Self.key) }
}

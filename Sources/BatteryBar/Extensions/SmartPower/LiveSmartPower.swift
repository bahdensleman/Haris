import Foundation
import IOKit.pwr_mgt
import BatteryBarCore

/// macOS's own idle-sleep assertion. It needs no admin rights, and macOS drops
/// it if Haris quits or crashes. With the display on it also keeps the display
/// awake; otherwise only the Mac.
final class IOPMSleepBlocker: SleepBlocker {
    func block(display: Bool) -> (() -> Void)? {
        let type = display ? kIOPMAssertionTypePreventUserIdleDisplaySleep : kIOPMAssertionTypePreventUserIdleSystemSleep
        var id: IOPMAssertionID = 0
        let result = IOPMAssertionCreateWithName(type as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                                 "Haris Smart Power is keeping your Mac awake" as CFString, &id)
        guard result == kIOReturnSuccess else { return nil }
        var released = false
        return {
            guard !released else { return }
            released = true
            IOPMAssertionRelease(id)
        }
    }
}

/// Smart Power's choices in Haris's preferences.
final class DefaultsSmartPowerStorage: SmartPowerStorage {
    static let key = "smartPower.v1"
    private let defaults: UserDefaults
    init(defaults: UserDefaults) { self.defaults = defaults }
    func load() -> Data? { defaults.data(forKey: Self.key) }
    func save(_ data: Data) throws { defaults.set(data, forKey: Self.key) }
}

/// The battery reading Haris already takes, followed only while asked.
final class RuntimePowerWatcher: PowerWatcher {
    private let runtime: MenuMonitoringRuntime
    init(runtime: MenuMonitoringRuntime) { self.runtime = runtime }

    func watch(_ update: @escaping (PowerState) -> Void) -> () -> Void {
        let token = runtime.subscribe(category: .battery, sources: [.batteryCharge]) { frames in
            for frame in frames {
                for detail in frame.details where detail.kind == .batteryCharge {
                    var value: ModuleDetail?
                    if case .available(let available) = detail.state { value = available }
                    update(Self.state(value))
                }
            }
        }
        // Refused: the battery is unknown, which counts as a reading.
        guard let token else { update(PowerState()); return {} }
        var stopped = false
        return { [weak runtime] in
            guard !stopped else { return }
            stopped = true
            runtime?.unsubscribe(token)
        }
    }

    /// A Mac without a battery is always on power; an unreadable battery is not known.
    static func state(_ detail: ModuleDetail?) -> PowerState {
        guard case .batteryCharge(let battery)? = detail else { return PowerState() }
        switch battery.presence {
        case .absent: return PowerState(percent: nil, onCharger: true)
        case .unknown: return PowerState()
        case .present:
            return PowerState(percent: battery.chargePercent?.value, onCharger: battery.powerSource.map { $0 == .adapter })
        }
    }
}

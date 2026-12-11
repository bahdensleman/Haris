import Foundation
import IOKit.ps

/// Relays a real switch between charger and battery. macOS's power signal also
/// fires for charge and time updates, so only a change of the providing power
/// source counts. It only notifies; reading the battery stays with the shared runtime.
/// Start and stop on the main thread; the observer must outlive its run-loop source.
public final class PowerSourceObserver {
    private let onChange: () -> Void
    private let currentType: () -> String?
    private var source: CFRunLoopSource?
    private var last: String?

    public init(currentType: @escaping () -> String? = PowerSourceObserver.providingType, onChange: @escaping () -> Void) {
        self.currentType = currentType
        self.onChange = onChange
    }
    deinit { stop() }

    /// "AC Power" or "Battery Power", as macOS reports the source providing power now.
    public static func providingType() -> String? {
        guard let snapshot = IOPSCopyPowerSourcesInfo()?.takeRetainedValue() else { return nil }
        return IOPSGetProvidingPowerSourceType(snapshot)?.takeUnretainedValue() as String?
    }

    /// Called for every macOS power signal; only a real switch reaches `onChange`.
    /// An unreadable source is ignored and does not reset what was last seen.
    public func signalReceived() {
        guard let type = currentType(), type != last else { return }
        last = type
        onChange()
    }

    /// Remembers the current source; `listening: false` skips the macOS signal (tests).
    public func start(listening: Bool = true) {
        last = currentType()
        guard listening, source == nil else { return }
        let context = Unmanaged.passUnretained(self).toOpaque()
        guard let created = IOPSNotificationCreateRunLoopSource({ context in
            guard let context else { return }
            Unmanaged<PowerSourceObserver>.fromOpaque(context).takeUnretainedValue().signalReceived()
        }, context)?.takeRetainedValue() else { return }
        CFRunLoopAddSource(CFRunLoopGetMain(), created, .defaultMode)
        source = created
    }

    public func stop() {
        guard let source else { return }
        CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .defaultMode)
        self.source = nil
    }
}

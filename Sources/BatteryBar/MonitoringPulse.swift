import Foundation
import BatteryBarCore

/// Wakes the main thread for the monitoring runtime only when work is due
/// (1.1.1 T4a item 1), instead of a 0.25 s repeating timer. It fires at the
/// runtime's next wake, and after a read finishes: at once for a prompt one or
/// one a read of its family waited for (unless a wake is due within
/// `familyDelay` anyway), else within `deliveryDelay`. It never fires twice
/// within `floor`.
/// Reads finish on Core's queue, so every entry point takes the lock.
final class MonitoringPulse {
    /// Never fire twice within this many seconds, as the old repeating timer.
    static let floor = 0.25
    /// A read that waited for its family takes the next wake if one is due within
    /// this many seconds, so a 1 s source carries it without an extra wake.
    static let familyDelay = 1.0
    /// An ordinary finished read reaches the UI within this many seconds.
    static let deliveryDelay = 2.0

    private let clock: () -> Double
    private let after: (Double, @escaping () -> Void) -> (() -> Void)
    private let lock = NSLock()
    private var tick: (() -> Void)?
    /// The runtime's next wake, replaced at each reschedule.
    private var due: Double?
    /// A finished read waiting to be shown; only a fire clears it.
    private var delivery: Double?
    private var lastFire: Double?
    private var armed: (at: Double, cancel: () -> Void)?
    private var generation: UInt64 = 0

    init(clock: @escaping () -> Double, after: @escaping (_ delay: Double, _ fire: @escaping () -> Void) -> (() -> Void)) {
        self.clock = clock; self.after = after
    }

    /// The live pulse: a main-queue timer, which also runs while a menu is open.
    static func live(clock: @escaping () -> Double) -> MonitoringPulse {
        MonitoringPulse(clock: clock, after: { delay, fire in
            let timer = DispatchSource.makeTimerSource(queue: .main)
            timer.setEventHandler(handler: fire)
            timer.schedule(deadline: .now() + max(0, delay), leeway: .milliseconds(50))
            timer.resume()
            return { timer.cancel() }
        })
    }

    /// The runtime's `startPulse`: begins pulsing with `tick`; the result stops it.
    func start(_ tick: @escaping () -> Void) -> () -> Void {
        lock.lock(); defer { lock.unlock() }
        self.tick = tick
        due = clock(); delivery = nil
        arm()
        return { [weak self] in self?.stop() }
    }
    private func stop() {
        lock.lock(); defer { lock.unlock() }
        tick = nil; due = nil; delivery = nil
        armed?.cancel(); armed = nil
    }
    /// The runtime's next wake, recomputed on the main thread.
    func schedule(_ next: Double?) {
        lock.lock(); defer { lock.unlock() }
        guard tick != nil else { return }
        due = next
        arm()
    }
    /// A read finished, on any thread.
    func settled(_ settle: MonitoringSettle) {
        lock.lock(); defer { lock.unlock() }
        guard tick != nil else { return }
        let now = clock()
        let delay: Double
        switch settle {
        case .prompt: delay = 0
        case .familyDue: delay = due.map { $0 - now <= Self.familyDelay } == true ? Self.familyDelay : 0
        // Early by `floor`, so waiting for a due wake never passes `deliveryDelay`.
        case .ordinary: delay = Self.deliveryDelay - Self.floor
        }
        delivery = min(delivery ?? .infinity, now + delay)
        arm()
    }
    private func arm() {
        guard var wanted = [due, delivery].compactMap({ $0 }).filter(\.isFinite).min() else {
            armed?.cancel(); armed = nil; return
        }
        // A delivery just before the next due wake waits for it: one wake, not two.
        if let due, due.isFinite, due > wanted, due - wanted <= Self.floor { wanted = due }
        let at = max(wanted, (lastFire ?? -.infinity) + Self.floor)
        if armed?.at == at { return }
        armed?.cancel()
        generation &+= 1
        let current = generation
        armed = (at, after(at - clock()) { [weak self] in self?.fire(current) })
    }
    private func fire(_ current: UInt64) {
        lock.lock()
        guard current == generation, let tick else { lock.unlock(); return }
        lastFire = clock(); due = nil; delivery = nil; armed = nil
        lock.unlock()
        tick()
    }
}

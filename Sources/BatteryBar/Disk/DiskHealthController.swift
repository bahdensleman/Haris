import Foundation
import BatteryBarCore
import BatteryBarPlatform

/// Demand and observable state belong to the main thread. Only the immutable
/// read closure runs on the worker; results return through the main executor.
enum DiskHealthConsumer: Hashable { case overview, extensionsTool, alert, diskPopover }
final class DiskHealthController {
    private let read: () -> DiskHealthResult
    private let clock: () -> Double
    private let now: () -> Date
    private let inBackground: (@escaping () -> Void) -> Void
    private let onMain: (@escaping () -> Void) -> Void
    private let every: (Double, @escaping () -> Void) -> () -> Void
    private var consumers = Set<DiskHealthConsumer>()
    private var stopTimer: (() -> Void)?
    private var generation: UInt64 = 0
    private var inFlight = false
    var isReading: Bool { inFlight && !stopped }
    private var changeObservers: [UUID: () -> Void] = [:]
    private var stopped = false
    private var refreshAfterFlight = false
    private var observers: [UUID: (DiskHealthSnapshot, UInt64) -> Void] = [:]
    private(set) var readSequence: UInt64 = 0
    private(set) var snapshot: DiskHealthSnapshot?

    init(read: @escaping () -> DiskHealthResult, clock: @escaping () -> Double,
         now: @escaping () -> Date,
         inBackground: @escaping (@escaping () -> Void) -> Void,
         onMain: @escaping (@escaping () -> Void) -> Void,
         every: @escaping (Double, @escaping () -> Void) -> () -> Void) {
        self.read = read; self.clock = clock; self.now = now
        self.inBackground = inBackground; self.onMain = onMain; self.every = every
    }
    @discardableResult func observe(_ callback: @escaping (DiskHealthSnapshot, UInt64) -> Void) -> UUID {
        let id = UUID(); observers[id] = callback; return id
    }
    /// Presentation changes include starting a read; result observers (alerts)
    /// still receive only completed, current evidence.
    @discardableResult func observeChanges(_ callback: @escaping () -> Void) -> UUID {
        let id = UUID(); changeObservers[id] = callback; return id
    }
    func removeChangeObserver(_ id: UUID) { changeObservers[id] = nil }
    /// Read-only test seam: how many change observers are registered (a closed popover leaves none behind).
    var changeObserverCount: Int { changeObservers.count }
    private func changed() { for callback in Array(changeObservers.values) { callback() } }
    func removeObserver(_ id: UUID) { observers[id] = nil }
    func demand(_ consumer: DiskHealthConsumer, active: Bool) {
        guard !stopped else { return }
        if active { consumers.insert(consumer) } else { consumers.remove(consumer) }
        if consumers.contains(.alert), stopTimer == nil {
            stopTimer = every(DiskHealthSnapshot.cacheLifetime) { [weak self] in
                guard let self, !self.stopped, self.consumers.contains(.alert) else { return }
                if self.snapshot.map({ self.clock() - $0.capturedAt >= DiskHealthSnapshot.cacheLifetime }) ?? true {
                    self.checkNow()
                }
            }
        } else if !consumers.contains(.alert) { stopTimer?(); stopTimer = nil }
        if active, snapshot?.isFresh(at: clock()) != true { checkNow() }
    }
    func checkNow() {
        guard !stopped, !inFlight else { return }
        inFlight = true
        readSequence &+= 1
        let sequence = readSequence, turn = generation, captured = clock(), wall = now()
        let read = self.read, onMain = self.onMain
        changed()
        inBackground { [weak self] in
            let result = read()
            let sample = DiskHealthSnapshot(result: result, capturedAt: captured, checkedAt: wall)
            onMain { [weak self] in self?.finish(sample, sequence: sequence, turn: turn) }
        }
    }
    private func finish(_ sample: DiskHealthSnapshot, sequence: UInt64, turn: UInt64) {
        inFlight = false
        defer { changed() }
        guard !stopped else { return }
        guard turn == generation else {
            if refreshAfterFlight, !consumers.isEmpty { refreshAfterFlight = false; checkNow() }
            return
        }
        // A failed refresh must not turn old evidence into a fresh success.
        // Observers still see the error, so alerts never re-evaluate old evidence.
        if sample.result.state != .readError || snapshot == nil { snapshot = sample }
        for callback in Array(observers.values) { callback(sample, sequence) }
    }
    func wake() {
        guard !stopped else { return }
        generation &+= 1
        if inFlight { refreshAfterFlight = true }
        else if !consumers.isEmpty, snapshot?.isFresh(at: clock()) != true { checkNow() }
    }
    func shutdown() {
        guard !stopped else { return }
        stopped = true; generation &+= 1
        stopTimer?(); stopTimer = nil; observers.removeAll(); consumers.removeAll()
        changed(); changeObservers.removeAll()
    }
    static func live(clock: @escaping () -> Double) -> DiskHealthController {
        let reader = DiskHealthReader(shell: { Shell.run($0, $1, timeout: $2, maxBytes: $3) })
        let queue = DispatchQueue(label: "com.bysamra.Haris.drive-health", qos: .utility)
        return DiskHealthController(read: reader.read, clock: clock, now: Date.init,
            inBackground: { queue.async(execute: DispatchWorkItem(block: $0)) },
            onMain: { DispatchQueue.main.async(execute: $0) }, every: AlertsController.repeating)
    }
}

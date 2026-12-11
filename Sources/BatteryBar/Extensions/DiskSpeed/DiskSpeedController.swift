import Foundation
import BatteryBarCore
import BatteryBarPlatform

/// The UI requests cancellation; only the worker can report closed handles.
final class DiskSpeedCancellation {
    private let lock = NSLock()
    private var value = false
    var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return value }
    func cancel() { lock.lock(); value = true; lock.unlock() }
}
struct DiskSpeedTarget {
    let device: UInt64
    let io: DiskSpeedIO
}
struct DiskSpeedEnvironment {
    var prepare: (URL, @escaping (Result<DiskSpeedTarget, DiskSpeedFailure>) -> Void) -> Void
    var execute: (DiskSpeedIO, DiskSpeedCancellation, @escaping (DiskSpeedStage) -> Void, @escaping (DiskSpeedOutcome) -> Void) -> Void
    var cleanup: (DiskSpeedIO, @escaping (Bool) -> Void) -> Void = { io,done in done(io.closeAndRemove()) }
    var preflight: (URL, @escaping (Result<UInt64?,DiskSpeedFailure>) -> Void) -> Void = { _,done in done(.success(nil)) }
}
/// All methods and callbacks are main-thread confined; blocking effects are in the injected worker.
final class DiskSpeedController {
    private(set) var folder: URL?
    private(set) var stage: DiskSpeedStage = .idle
    private(set) var latest: DiskSpeedResult?
    private(set) var message = "Select a local folder, review the cost, then start."
    var onChange: () -> Void = {}
    var busy: Bool { runID != nil }
    var folderSummary: String {
        guard let folder else { return "Selected folder" }
        let leaf = DiskSpeedScratch.folderLabel(folder)
        return leaf.contains("@") ? "Selected folder" : String(leaf.filter { !$0.isNewline }.prefix(100))
    }
    private let environment: DiskSpeedEnvironment
    private let lease: DiagnosticLease
    private var leaseObserver: UUID?
    private var idleWaiters: [() -> Void] = []
    private var runID: UUID?
    private var cancellation: DiskSpeedCancellation?
    private var reservation: DiagnosticLease.Token?
    private var selectionID = UUID(), checking = false
    private var preflightFailure: DiskSpeedFailure?
    private var selectedDevice: UInt64?
    private var cleanupLocation: String?
    var canStart: Bool {
        guard !busy, !checking, folder != nil, preflightFailure == nil else { return false }
        return lease.isAvailable(selectedDevice == nil ? .networkSpeed : .diskSpeed,device:selectedDevice)
    }
    var startReason: String? {
        if let preflightFailure { return Self.refusalMessage(preflightFailure) }
        if !busy && !checking && folder != nil && !canStart { return Self.refusalMessage(.busy) }
        return nil
    }
    deinit { if let leaseObserver {lease.removeObserver(leaseObserver)} }
    init(environment: DiskSpeedEnvironment, lease: DiagnosticLease) {
        self.environment = environment; self.lease = lease
        leaseObserver=lease.observe { [weak self] in
            if Thread.isMainThread {self?.onChange()}
            else {DispatchQueue.main.async { [weak self] in self?.onChange() }}
        }
    }
    func select(_ folder: URL) {
        guard !busy, folder.isFileURL else { return }
        self.folder = folder; stage = .idle
        let id = UUID(); selectionID = id; checking = true; preflightFailure = nil; selectedDevice = nil
        message = "Checking selected folder…"; onChange()
        environment.preflight(folder) { [weak self] result in
            guard let self, selectionID == id else { return }; checking = false
            switch result {
            case .success(let device): selectedDevice = device; message = "Writes up to 512 MiB of temporary data and keeps 5 GiB free."
            case .failure(let failure): preflightFailure = failure; message = Self.refusalMessage(failure)
            }
            onChange()
        }
    }
    @discardableResult func start() -> Bool {
        guard canStart, let folder else { return false }
        let id = UUID(), cancel = DiskSpeedCancellation()
        cleanupLocation = nil
        runID = id; cancellation = cancel; stage = .preparing; message = "Checking the selected folder…"; onChange()
        var prepared = false
        environment.prepare(folder) { [self] outcome in
            guard runID == id, !prepared else { return }
            prepared = true
            switch outcome {
            case .failure(let failure):
                finish(id, .init(result: nil, failure: failure, cleanupSucceeded: true))
            case .success(let target):
                cleanupLocation = target.io.cleanupLocation
                guard !cancel.isCancelled else {
                    environment.cleanup(target.io) { [self] cleaned in finish(id, .init(result:nil,failure:.cancelled,cleanupSucceeded:cleaned)) }; return
                }
                guard let token = lease.acquire(.diskSpeed, device: target.device) else {
                    environment.cleanup(target.io) { [self] cleaned in finish(id, .init(result:nil,failure:.busy,cleanupSucceeded:cleaned)) }; return
                }
                reservation = token
                stage = .writing; message = "Writing test data…"; onChange()
                environment.execute(target.io, cancel, { [weak self] value in
                    guard let self, runID == id else { return }
                    guard !cancel.isCancelled else { return }
                    stage = value; message = value.rawValue.capitalized + "…"; onChange()
                }, { [self] result in finish(id, result) })
            }
        }
        return true
    }
    static func refusalMessage(_ failure: DiskSpeedFailure) -> String {
        switch failure {
        case .capacity: return "Not enough free space: 512 MiB plus 5 GiB kept free is required."
        case .readOnly: return "The selected volume is read-only."
        case .busy: return "This disk is being ejected or another speed test is running."
        case .notLocal: return "Choose a local volume."
        default: return "The selected folder is unavailable."
        }
    }
    func cancel() {
        guard busy else { return }
        cancellation?.cancel(); stage = .stopping
        message = "Stopping — waiting for file work and cleanup to finish."; onChange()
    }
    func whenIdle(_ completion: @escaping () -> Void) {
        if busy { idleWaiters.append(completion) } else { completion() }
    }
    static func live(lease: DiagnosticLease) -> DiskSpeedController {
        let queue = DispatchQueue(label: "Haris disk speed", qos: .utility)
        return .init(environment: .init(prepare: { url, done in
            queue.async {
                let outcome: Result<DiskSpeedTarget, DiskSpeedFailure>
                do { let scratch = try DiskSpeedScratch.open(folder: url); outcome = .success(.init(device: scratch.device, io: scratch.makeIO())) }
                catch { outcome = .failure((error as? DiskSpeedFailure) ?? .unavailable) }
                DispatchQueue.main.async { done(outcome) }
            }
        }, execute: { io, cancel, progress, done in
            queue.async {
                let result = DiskSpeedAdapter.run(io: io, clock: { ProcessInfo.processInfo.systemUptime },
                    cancelled: { cancel.isCancelled }, progress: { stage in DispatchQueue.main.async { progress(stage) } })
                DispatchQueue.main.async { done(result) }
            }
        }, cleanup: { io,done in
            queue.async { let clean = io.closeAndRemove(); DispatchQueue.main.async { done(clean) } }
        }, preflight: { url,done in
            queue.async {
                let result: Result<UInt64?,DiskSpeedFailure>
                do {
                    let scratch = try DiskSpeedScratch.open(folder:url), io = scratch.makeIO()
                    defer { _ = io.closeAndRemove() }
                    guard DiskSpeedPolicy.hasCapacity(try io.validate(),remaining:DiskSpeedPolicy.payload) else { throw DiskSpeedFailure.capacity }
                    result = .success(scratch.device) // Only Start reserves a lease.
                } catch { result = .failure((error as? DiskSpeedFailure) ?? .unavailable) }
                DispatchQueue.main.async { done(result) }
            }
        }), lease: lease)
    }
    private func finish(_ id: UUID, _ outcome: DiskSpeedOutcome) {
        guard runID == id else { return }
        let cancelled = cancellation?.isCancelled == true || outcome.failure == .cancelled
        if let reservation { lease.release(reservation) }
        reservation = nil; runID = nil; cancellation = nil
        if !outcome.cleanupSucceeded {
            stage = .failed; message = "Cleanup could not be confirmed. " + (cleanupLocation ?? "Look for Haris Speed Test in “\(folderSummary)”.")
        } else if cancelled {
            stage = .cancelled; message = "Test cancelled. Cleanup finished."
        } else if let result = outcome.result, outcome.failure == nil {
            latest = result; stage = .completed; message = "Sequential file test completed. Results reflect this test, not raw device performance."
        } else {
            stage = .failed
            switch outcome.failure {
            case .capacity: message = Self.refusalMessage(.capacity)
            case .readOnly: message = "The selected volume is read-only."
            case .busy: message = "This disk is being ejected or another speed test is running."
            case .notLocal: message = "Choose a local volume."
            case .changed: message = "The selected disk changed or disconnected."
            case .timeout: message = "The test reached its time limit. Partial readings were discarded."
            default: message = "Could not complete the test. Check access to the selected local folder."
            }
        }
        let waiters = idleWaiters; idleWaiters = []
        waiters.forEach { $0() }
        onChange()
    }
}

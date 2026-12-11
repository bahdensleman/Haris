import Foundation
import BatteryBarCore
import BatteryBarPlatform

final class NetworkSpeedCancellation {
    private let lock = NSLock()
    private var value = false
    var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return value }
    func cancel() { lock.lock(); value = true; lock.unlock() }
}
struct NetworkSpeedEnvironment {
    var execute: (NetworkSpeedCancellation, @escaping () -> Void, @escaping (NetworkSpeedOutcome) -> Void) -> Void
}
final class NetworkSpeedController {
    enum Stage { case idle, running, stopping, completed, failed, cancelled }
    private(set) var stage: Stage = .idle
    private(set) var latest: NetworkSpeedResult?
    private(set) var message = "Start a test when you are ready."
    var onChange: () -> Void = {}
    var busy: Bool { reservation != nil }
    var showsProgress: Bool { stage == .running || stage == .stopping }
    var canStart: Bool {
        !busy && lease.isAvailable(.networkSpeed)
    }
    var startReason: String? { !busy && !canStart ? "Another speed test is running." : nil }
    private var reservation: DiagnosticLease.Token?
    private var cancellation: NetworkSpeedCancellation?
    private var waiters: [() -> Void] = []
    private let environment: NetworkSpeedEnvironment
    private let lease: DiagnosticLease
    private var leaseObserver: UUID?
    deinit { if let leaseObserver {lease.removeObserver(leaseObserver)} }
    init(environment: NetworkSpeedEnvironment, lease: DiagnosticLease) {
        self.environment=environment;self.lease=lease
        leaseObserver=lease.observe { [weak self] in
            if Thread.isMainThread {self?.onChange()}
            else {DispatchQueue.main.async { [weak self] in self?.onChange() }}
        }
    }
    @discardableResult func start() -> Bool {
        guard !busy else { return false }
        guard let token = lease.acquire(.networkSpeed) else { message = "Another speed test is running."; onChange(); return false }
        let cancel = NetworkSpeedCancellation(); cancellation = cancel; reservation = token
        stage = .running; message = "Testing download, upload and responsiveness…"; onChange()
        environment.execute(cancel, { [weak self] in
            guard let self, reservation == token else { return }
            stage = .stopping; message = "Stopping — waiting for the test process to finish."; onChange()
        }, { [self] outcome in
            guard reservation == token else { return }
            lease.release(token); reservation = nil; cancellation = nil
            if cancel.isCancelled || outcome.failure == .cancelled {
                stage = .cancelled; message = "Test cancelled."
            } else if let result = outcome.result, outcome.failure == nil {
                latest = result; stage = .completed; message = "Test completed. Results reflect the connection during this test."
            } else {
                stage = .failed
                switch outcome.failure {
                case .timeout: message = "The test reached its time limit."
                case .outputLimit: message = "The test produced more output than could be safely read."
                default: message = "Could not complete the test. The connection or this macOS version may not support it."
                }
            }
            let callbacks = waiters; waiters = []; callbacks.forEach { $0() }; onChange()
        })
        return true
    }
    func cancel() {
        guard busy else { return }; cancellation?.cancel(); stage = .stopping
        message = "Stopping — waiting for the test process to finish."; onChange()
    }
    func whenIdle(_ completion: @escaping () -> Void) { if busy { waiters.append(completion) } else { completion() } }
    static func live(lease: DiagnosticLease) -> NetworkSpeedController {
        let queue = DispatchQueue(label: "Haris network speed", qos: .utility)
        return .init(environment: .init(execute: { cancel, stopping, done in
            queue.async {
                let result = NetworkSpeedAdapter.run(process: .live(), cancelled: { cancel.isCancelled },
                    stopping: { DispatchQueue.main.async(execute: stopping) })
                DispatchQueue.main.async { done(result) }
            }
        }), lease: lease)
    }
}

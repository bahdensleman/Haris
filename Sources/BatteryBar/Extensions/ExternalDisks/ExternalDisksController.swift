import AppKit
import BatteryBarCore
import BatteryBarPlatform

struct ExternalDisksEnvironment {
    var load: (@escaping (ExternalDiskSnapshot) -> Void) -> Void
    var users: (ExternalDisk, @escaping (DiskUsageEvidence) -> Void) -> Void
    var operations: ExternalDiskOperations
    var schedule: (TimeInterval, @escaping () -> Void) -> Void = { _, _ in }
}
/// App-owned; a page only subscribes to presentation and never owns an eject.
final class ExternalDisksController {
    private(set) var snapshot = ExternalDiskSnapshot(disks: [], available: false)
    private(set) var loading = false
    let adapter: ExternalDiskAdapter
    private let environment: ExternalDisksEnvironment
    private var generation = UUID()
    private var observers: [UUID: () -> Void] = [:]
    private var usagePending = false
    init(environment: ExternalDisksEnvironment, lease: DiagnosticLease = DiagnosticLease()) {
        self.environment = environment
        var operations = environment.operations
        let unmount = operations.unmount, eject = operations.eject, nativeReason = operations.refusalReason
        var leaseRefusal: ExternalDiskRefusal?
        operations.refusalReason = { leaseRefusal ?? nativeReason() }
        // These callbacks, like the adapter, are confined to the main thread.
        var held: [UInt64: DiagnosticLease.Token] = [:]
        operations.unmount = { disk, done in
            leaseRefusal = nil
            guard let token = lease.acquire(.eject, device: disk.identity) else { leaseRefusal = .speedTest; done(false); return }
            held[disk.identity] = token
            var delivered = false
            unmount(disk) { success in
                guard !delivered else { return }; delivered = true
                if !success { held[disk.identity] = nil; lease.release(token) }
                done(success)
            }
        }
        operations.eject = { disk, done in
            guard let token = held[disk.identity] else { done(false); return }
            var delivered = false
            eject(disk) { success in
                guard !delivered else { return }; delivered = true
                held[disk.identity] = nil; lease.release(token); done(success)
            }
        }
        adapter = .init(operations: operations)
        adapter.onChange = { [weak self] in self?.publish() }
        adapter.onRequest = { [weak self] in self?.environment.schedule(30) { [weak self] in self?.adapter.updateWatchdog() } }
    }
    func refresh() {
        guard !adapter.isBusy else { return }
        generation = UUID(); let token = generation; loading = true; publish()
        var delivered = false
        environment.load { [weak self] value in
            guard let self, generation == token, !delivered, !adapter.isBusy else { return }
            delivered = true; snapshot = value; loading = false; adapter.clearResults(); publish()
        }
    }
    func confirmation(for ids: [String]? = nil) -> ExternalDiskConfirmation? {
        guard !loading, !adapter.isBusy else { return nil }
        return snapshot.confirmation(for: ids)
    }
    @discardableResult func confirm(_ value: ExternalDiskConfirmation) -> Bool {
        guard !loading, !adapter.isBusy,
              snapshot.confirmation(for: value.disks.map(\.id)) == value else { return false }
        guard adapter.start(value) else { return false }
        return true
    }
    func users(of id: String, completion: @escaping (DiskUsageEvidence?) -> Void) {
        guard !usagePending else { return }
        guard !loading, !adapter.isBusy,
              let disk = snapshot.confirmation(for: [id])?.disks.first else { completion(nil); return }
        usagePending = true; let token = generation
        var delivered = false
        environment.users(disk) { [weak self] evidence in
            guard let self, !delivered else { return }
            delivered = true; usagePending = false
            guard generation == token, !adapter.isBusy, snapshot.disks.contains(disk) else { completion(nil); return }
            completion(evidence)
        }
    }
    func observe(_ callback: @escaping () -> Void) -> UUID {
        let id = UUID(); observers[id] = callback; callback(); return id
    }
    func removeObserver(_ id: UUID) { observers[id] = nil }
    private func publish() { for callback in Array(observers.values) { callback() } }
    func stopRemaining() { adapter.stopRemaining() }
    func cancelConfirmation() { /* No native request exists until confirm. */ }

    static func live(naming: ProcessNaming, lease: DiagnosticLease = DiagnosticLease()) -> ExternalDisksController {
        let reader = ExternalDiskSystem.live()
        var refusal = ExternalDiskRefusal(status: 0, message: nil)
        let queue = DispatchQueue(label: "Haris external disks", qos: .utility)
        let load: (@escaping (ExternalDiskSnapshot) -> Void) -> Void = { done in
            queue.async { let value = reader.snapshot(); DispatchQueue.main.async { done(value) } }
        }
        return .init(environment: .init(load: load, users: { disk, done in
            queue.async {
                let value = reader.users(of: disk)
                DispatchQueue.main.async {
                    // Reuse the app's existing identity resolver, without keeping an additional process history.
                    let named = value.naming { naming.pid($0.processID, $0.name).name }
                    done(named)
                }
            }
        }, operations: .init(snapshot: load,
            unmount: { ExternalDiskSystem.submit($0, unmount: true, refusal: { refusal = $0 }, completion: $1) },
            eject: { ExternalDiskSystem.submit($0, unmount: false, refusal: { refusal = $0 }, completion: $1) },
            clock: { ProcessInfo.processInfo.systemUptime }, refusalReason: { refusal }),
            schedule: { delay, work in DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work) }), lease: lease)
    }
}

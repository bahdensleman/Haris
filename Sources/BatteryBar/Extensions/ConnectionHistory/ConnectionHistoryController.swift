import Foundation
import BatteryBarCore
import BatteryBarPlatform

struct ConnectionHistoryEnvironment {
    var load: (@escaping (ConnectionHistory?) -> Void) -> Void
    var save: (ConnectionHistory, @escaping (Bool) -> Void) -> Void
    var clear: (@escaping (ConnectionHistory?) -> Void) -> Void
    var flush: (@escaping () -> Void) -> Void
    var recordingEnabled: () -> Bool
    var setRecording: (Bool) -> Void
    var observe: (@escaping (ConnectionPathState) -> Void) -> () -> Void
    var now: () -> Date
    var monotonic: () -> Double
    var loadWriteFailed: () -> Bool = { false }
}
final class ConnectionHistoryController {
    private(set) var history = ConnectionHistory()
    private(set) var enabled = false
    private(set) var recording = false
    private(set) var available = true
    private(set) var loading = false
    private(set) var message = "Recording is off."
    var onChange: () -> Void = {}
    private let environment: ConnectionHistoryEnvironment
    /// What the page shows and counts: expiry is a view by the current wall clock;
    /// `history.records` (all kept rows) is what is saved.
    var visibleRecords: [ConnectionRecord] { history.visible(now: environment.now()) }
    var interruptionCount: Int { history.interruptionCount(now: environment.now()) }
    var observedInterruptionSeconds: Double { history.observedInterruptionSeconds(now: environment.now()) }
    private var started = false, awake = true
    private var generation = UUID()
    private var stopObservation: (() -> Void)?
    init(environment: ConnectionHistoryEnvironment) { self.environment = environment }
    func start() {
        guard !started else { return }; started = true; loading = true
        enabled = environment.recordingEnabled(); let token = generation
        var delivered = false
        environment.load { [weak self] value in
            guard let self, started, generation == token, !delivered else { return }; delivered = true
            loading = false; available = value != nil
            if let value { history = value }; reconcile()
            if environment.loadWriteFailed() { message += " History loaded, but the trimmed copy could not be saved."; onChange() }
        }
    }
    func setEnabled(_ value: Bool) {
        guard !loading, value != enabled else { return }
        enabled = value; environment.setRecording(value); reconcile()
    }
    func clear() {
        guard !loading else { return }
        stop(.stopped); generation = UUID(); let token = generation; loading = true; onChange()
        var delivered = false
        environment.clear { [weak self] value in
            guard let self, generation == token, !delivered else { return }; delivered = true
            loading = false; available = value != nil
            if let value { history = value }
            reconcile()
        }
    }
    func sleep() { awake = false; reconcile() }
    func wake() { awake = true; reconcile() }
    func shutdown(_ completion: @escaping () -> Void = {}) {
        started = false; stop(.stopped); generation = UUID(); environment.flush(completion)
    }
    private func stop(_ reason: ConnectionEndReason, save: Bool = true) {
        guard recording else { return }
        recording = false; generation = UUID(); stopObservation?(); stopObservation = nil
        let before = history.records
        history.end(reason, wall: environment.now(), monotonic: environment.monotonic())
        // Persist only a record actually appended or closed; never an in-memory expiry alone.
        if save && available && history.records != before { persist() }
    }
    private func reconcile() {
        if started && !loading && available {
            // A lifecycle tick builds clock trust even while not recording; save whatever it changed.
            let before = history.records; history.prune(now: environment.now(), monotonic: environment.monotonic())
            if history.records != before { persist() }
        }
        if !started || !enabled || !awake || !available || loading {
            stop(!awake ? .sleep : .recordingOff)
        } else if !recording {
            recording = true; generation = UUID(); let token = generation
            let cancel = environment.observe { [weak self] state in
                guard let self, generation == token, recording, enabled, awake else { return }
                // Save any change, including a clock-change close that appends nothing.
                let before = history.records
                history.observe(state, wall: environment.now(), monotonic: environment.monotonic())
                if history.records != before { persist() }
                onChange()
            }
            if generation == token && recording { stopObservation = cancel } else { cancel() }
        }
        if !available { message = "History is unavailable. Existing data has been preserved; Clear History can reset it." }
        else if !awake { message = "Not observed while your Mac is asleep." }
        else { message = recording ? "Recording local connection changes." : "Recording is off. Existing history is kept." }
        onChange()
    }
    private func persist() {
        let token = generation
        environment.save(history) { [weak self] success in
            guard let self, generation == token else { return }
            if !success {
                available = false; stop(.stopped, save: false)
                message = "Could not save history. Recording stopped; the last saved file was preserved."; onChange()
            }
        }
    }
    static func live() -> ConnectionHistoryController {
        let queue = DispatchQueue(label: "Haris connection history storage", qos: .utility)
        let adapter = ConnectionHistoryAdapter(storage: ConnectionHistoryAdapter.liveStorage())
        let key = "haris.connectionHistory.recording"
        var loadWriteFailed = false
        return .init(environment: .init(load: { done in
            queue.async { let value = try? adapter.load(now: Date()); let warning = adapter.lastWriteFailed; DispatchQueue.main.async { loadWriteFailed = warning; done(value) } }
        }, save: { value, done in
            queue.async { let success = (try? adapter.save(value)) != nil; DispatchQueue.main.async { done(success) } }
        }, clear: { done in
            queue.async { let value = try? adapter.clear(); DispatchQueue.main.async { done(value) } }
        }, flush: { done in queue.async { DispatchQueue.main.async(execute: done) } },
            recordingEnabled: { UserDefaults.standard.bool(forKey: key) }, setRecording: { UserDefaults.standard.set($0, forKey: key) },
            observe: ConnectionHistoryAdapter.observe, now: Date.init, monotonic: { ProcessInfo.processInfo.systemUptime }, loadWriteFailed: { loadWriteFailed }))
    }
}

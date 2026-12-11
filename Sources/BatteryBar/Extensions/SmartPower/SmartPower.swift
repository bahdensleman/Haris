import Foundation

/// Smart Power's saved choices (Issue #225).
struct SmartPowerSettings: Codable, Equatable {
    /// Keep the display on too, not only the Mac.
    var keepDisplayOn = false
    /// Stay awake while Haris's Downloads has a running download.
    var whileDownloading = false
    /// Never keep the Mac awake on battery.
    var onlyOnCharger = false
    /// On battery below this percent, keeping awake stops; 0 means never.
    var stopBelow: Double = 20

    static let stopChoices: [Double] = [10, 20, 30, 0]
    /// Seconds for each manual choice; nil is until stopped.
    static let durations: [Double?] = [3_600, 7_200, 14_400, nil]
    init() {}

    var isValid: Bool { stopBelow.isFinite && (0..<100).contains(stopBelow) }

    private enum CodingKeys: String, CodingKey { case keepDisplayOn, whileDownloading, onlyOnCharger, stopBelow }
    /// A choice missing from what was saved keeps its default.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        keepDisplayOn = try c.decodeIfPresent(Bool.self, forKey: .keepDisplayOn) ?? keepDisplayOn
        whileDownloading = try c.decodeIfPresent(Bool.self, forKey: .whileDownloading) ?? whileDownloading
        onlyOnCharger = try c.decodeIfPresent(Bool.self, forKey: .onlyOnCharger) ?? onlyOnCharger
        stopBelow = try c.decodeIfPresent(Double.self, forKey: .stopBelow) ?? stopBelow
    }
}

/// The power source as Smart Power needs it; nil means not known.
struct PowerState: Equatable {
    var percent: Double?
    var onCharger: Bool?
}

/// Keeps the Mac from idle sleep; the returned closure lets it sleep again.
protocol SleepBlocker: AnyObject {
    /// nil when macOS refused.
    func block(display: Bool) -> (() -> Void)?
}

/// Follows the power source; the returned closure stops following.
protocol PowerWatcher: AnyObject {
    func watch(_ update: @escaping (PowerState) -> Void) -> () -> Void
}

protocol SmartPowerStorage: AnyObject {
    func load() -> Data?
    func save(_ data: Data) throws
}

enum SmartPowerStatus: Equatable {
    case sleepsNormally
    /// Kept awake by hand; nil `until` is until stopped.
    case awake(until: Date?, display: Bool)
    case awakeForDownloads(display: Bool)
    case waitingForCharger
    case stoppedLowBattery(limit: Double)
    /// Waiting for a fresh reading of the power source before holding.
    case checkingPower
    /// macOS didn't allow keeping the Mac awake.
    case refused
}

/// Decides when the Mac stays awake: by hand for a while or until stopped, or
/// while a download runs; never on battery below the chosen
/// limit, and only on the charger when asked. The battery is read only while
/// something wants the Mac awake. A session by hand isn't saved, so a restart
/// lets the Mac sleep. Confined to the main thread.
final class SmartPowerController {
    var downloadsRunning: () -> Bool = { false }
    private(set) var settings = SmartPowerSettings()
    private(set) var status: SmartPowerStatus = .sleepsNormally
    /// A session by hand exists, even while it waits for the charger.
    var hasSession: Bool { manual != nil }

    private let blocker: SleepBlocker
    private let power: PowerWatcher
    private let storage: SmartPowerStorage
    private let now: () -> Date
    private let after: (Double, @escaping () -> Void) -> () -> Void
    /// A session by hand; a nil `until` lasts until stopped.
    private var manual: (until: Date?, cancel: () -> Void)?
    private var hold: (display: Bool, release: () -> Void)?
    private var stopWatching: (() -> Void)?
    private var state = PowerState()
    /// A reading arrived since the battery was last asked for; an older one never decides.
    private var fresh = false
    /// Only the newest watch's readings count.
    private var watchTurn: UInt64 = 0
    /// The last session by hand ended on a low battery; shown until the next choice.
    private var endedLow = false
    private var refused = false
    private var started = false
    private var stopped = false
    private var observers: [UInt64: () -> Void] = [:]
    private var nextObserver: UInt64 = 0

    init(blocker: SleepBlocker, power: PowerWatcher, storage: SmartPowerStorage,
         now: @escaping () -> Date = Date.init,
         after: @escaping (Double, @escaping () -> Void) -> () -> Void) {
        self.blocker = blocker; self.power = power; self.storage = storage
        self.now = now; self.after = after
    }

    func start() {
        guard !started, !stopped else { return }
        started = true
        if let data = storage.load(), let saved = try? JSONDecoder().decode(SmartPowerSettings.self, from: data), saved.isValid {
            settings = saved
        }
        evaluate()
    }
    /// Saves first; a refused save changes nothing.
    @discardableResult func update(_ settings: SmartPowerSettings) -> Bool {
        guard !stopped, settings.isValid, let data = try? JSONEncoder().encode(settings) else { return false }
        do { try storage.save(data) } catch { return false }
        self.settings = settings
        endedLow = false
        evaluate()
        return true
    }
    /// Keeps the Mac awake for `seconds`, or until stopped when nil. Replaces any session by hand.
    @discardableResult func keepAwake(for seconds: Double?) -> Bool {
        guard started, !stopped else { return false }
        if let seconds { guard seconds.isFinite, seconds > 0 else { return false } }
        endManual()
        endedLow = false
        refused = false
        let cancel = seconds.map { after($0) { [weak self] in self?.evaluate() } } ?? {}
        manual = (seconds.map { now().addingTimeInterval($0) }, cancel)
        evaluate()
        return hold != nil
    }
    /// Ends the session by hand; the download rule still applies.
    func stop() {
        guard !stopped else { return }
        endManual()
        endedLow = false
        refused = false
        evaluate()
    }
    func downloadsChanged() { evaluate() }
    /// Timers stand still while the Mac sleeps: a time that ended meanwhile ends now.
    func wake() { evaluate() }
    func shutdown() {
        guard !stopped else { return }
        endManual()
        release()
        stopWatching?(); stopWatching = nil
        stopped = true
        observers.removeAll()
    }

    @discardableResult func observe(_ handler: @escaping () -> Void) -> UInt64 {
        nextObserver &+= 1
        observers[nextObserver] = handler
        return nextObserver
    }
    func removeObserver(_ token: UInt64) { observers.removeValue(forKey: token) }

    private func evaluate() {
        guard started, !stopped else { return }
        defer { changed() }
        if let until = manual?.until, now() >= until { endManual() }
        let downloads = settings.whileDownloading && downloadsRunning()
        guard manual != nil || downloads else {
            release()
            watch(false)
            status = refused ? .refused : endedLow ? .stoppedLowBattery(limit: settings.stopBelow) : .sleepsNormally
            return
        }
        watch(true)
        guard fresh else {
            release()
            status = .checkingPower
            return
        }
        // A Mac without a battery reports neither and is always on power.
        let onBattery = state.onCharger == false
        if onBattery, settings.stopBelow > 0, let percent = state.percent, percent < settings.stopBelow {
            release()
            status = .stoppedLowBattery(limit: settings.stopBelow)
            if manual != nil {
                endManual()
                endedLow = true
                if !downloads { watch(false) }
            }
            return
        }
        if settings.onlyOnCharger, onBattery {
            release()
            status = .waitingForCharger
            return
        }
        let display = settings.keepDisplayOn
        if hold?.display != display {
            release()
            guard let release = blocker.block(display: display) else {
                endManual()
                refused = true
                watch(false)
                status = .refused
                return
            }
            hold = (display, release)
            refused = false
        }
        status = manual.map { .awake(until: $0.until, display: display) } ?? .awakeForDownloads(display: display)
    }

    private func endManual() {
        manual?.cancel()
        manual = nil
    }
    private func release() {
        hold?.release()
        hold = nil
    }
    private func watch(_ on: Bool) {
        if on, stopWatching == nil {
            watchTurn &+= 1
            let turn = watchTurn
            fresh = false
            var started = false
            let stop = power.watch { [weak self] in
                guard let self, !self.stopped, turn == self.watchTurn else { return }
                self.state = $0
                self.fresh = true
                // A reading during `watch` itself is used by the evaluation that asked for it.
                if started { self.evaluate() }
            }
            started = true
            stopWatching = stop
        } else if !on, let stop = stopWatching {
            stopWatching = nil
            watchTurn &+= 1
            fresh = false
            stop()
        }
    }
    private func changed() {
        for handler in Array(observers.values) { handler() }
    }
}

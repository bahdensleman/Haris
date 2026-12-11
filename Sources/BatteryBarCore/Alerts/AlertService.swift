import Foundation

public enum AlertKind: String, CaseIterable, Codable { case heat, diskSpace, lowBattery, chargerDisconnected, busyApp, driveHealth, memoryPressure, batteryWarm, chargerConnected }

/// One alert rule. Heat fires above `threshold` °C and is ready again below `reset`.
/// Disk space (bytes free) and battery (percent) fire below `threshold` and are
/// ready again above `reset`. Memory pressure fires at macOS's pressure level
/// `threshold` or worse and is ready again at `reset` or better. Battery warm
/// fires above `threshold` °C while charging and is ready again below `reset`
/// while charging. The charger rules use neither value.
public struct AlertRule: Codable, Equatable {
    public var enabled: Bool
    public var threshold: Double
    public var reset: Double
    /// Seconds the value must stay past the threshold before the alert fires.
    public var dwell: Double
    public init(enabled: Bool, threshold: Double, reset: Double, dwell: Double) {
        self.enabled = enabled; self.threshold = threshold; self.reset = reset; self.dwell = dwell
    }
}

/// Every rule starts off but the glow-only Charger Connected (B10), which never
/// posts a notification. No notification can be sent, and no permission request
/// happens, until the owner turns a rule on.
public struct AlertSettings: Codable, Equatable {
    public var version = 1
    public var heat = AlertRule(enabled: false, threshold: 90, reset: 85, dwell: 120)
    public var diskSpace = AlertRule(enabled: false, threshold: 10_000_000_000, reset: 12_000_000_000, dwell: 60)
    public var lowBattery = AlertRule(enabled: false, threshold: 20, reset: 25, dwell: 60)
    public var chargerDisconnected = AlertRule(enabled: false, threshold: 0, reset: 0, dwell: 0)
    /// One app's CPU percent (100 is one full core) above `threshold` for `dwell`.
    public var busyApp = AlertRule(enabled: false, threshold: 80, reset: 50, dwell: 600)
    /// When the startup drive's own check says Failing; uses neither value.
    public var driveHealth = AlertRule(enabled: false, threshold: 0, reset: 0, dwell: 0)
    /// Seconds after a sent alert before the same rule may send again.
    public var cooldown: Double = 1_800
    /// macOS's memory pressure level Warning (2) or worse for 5 minutes; ready
    /// again at Normal (1). The page has no controls
    /// for its values.
    public var memoryPressure = AlertRule(enabled: false, threshold: 2, reset: 1, dwell: 300)
    /// The battery above 40 °C for 2 minutes while it charges; ready again below
    /// 38 °C while charging. A reminder, not a diagnosis. The page has no
    /// controls for its values.
    public var batteryWarm = AlertRule(enabled: false, threshold: 40, reset: 38, dwell: 120)
    /// B10: a glow, never a notification, when the Mac switches from battery to the
    /// charger; on by default. Uses no value.
    public var chargerConnected = AlertRule(enabled: true, threshold: 0, reset: 0, dwell: 0)
    /// B10: how the screen edges glow when an alert fires.
    public var glow = GlowSettings()
    public init() {}

    private enum CodingKeys: String, CodingKey {
        case version, heat, diskSpace, lowBattery, chargerDisconnected, busyApp, driveHealth, memoryPressure, batteryWarm, cooldown
        case chargerConnected, glow
    }
    /// Settings saved before a rule existed (Busy App, Drive Health, Memory
    /// Pressure, Battery Warm) have no key for it; they keep every other rule and get the new one, off.
    /// Before B10 there was no Charger Connected or glow: they get their defaults (on, Medium).
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decode(Int.self, forKey: .version)
        heat = try c.decode(AlertRule.self, forKey: .heat)
        diskSpace = try c.decode(AlertRule.self, forKey: .diskSpace)
        lowBattery = try c.decode(AlertRule.self, forKey: .lowBattery)
        chargerDisconnected = try c.decode(AlertRule.self, forKey: .chargerDisconnected)
        busyApp = try c.decodeIfPresent(AlertRule.self, forKey: .busyApp) ?? busyApp
        driveHealth = try c.decodeIfPresent(AlertRule.self, forKey: .driveHealth) ?? driveHealth
        memoryPressure = try c.decodeIfPresent(AlertRule.self, forKey: .memoryPressure) ?? memoryPressure
        batteryWarm = try c.decodeIfPresent(AlertRule.self, forKey: .batteryWarm) ?? batteryWarm
        cooldown = try c.decode(Double.self, forKey: .cooldown)
        chargerConnected = try c.decodeIfPresent(AlertRule.self, forKey: .chargerConnected) ?? chargerConnected
        glow = try c.decodeIfPresent(GlowSettings.self, forKey: .glow) ?? glow
    }

    public subscript(kind: AlertKind) -> AlertRule {
        get {
            switch kind {
            case .heat: return heat
            case .diskSpace: return diskSpace
            case .lowBattery: return lowBattery
            case .chargerDisconnected: return chargerDisconnected
            case .busyApp: return busyApp
            case .driveHealth: return driveHealth
            case .memoryPressure: return memoryPressure
            case .batteryWarm: return batteryWarm
            case .chargerConnected: return chargerConnected
            }
        }
        set {
            switch kind {
            case .heat: heat = newValue
            case .diskSpace: diskSpace = newValue
            case .lowBattery: lowBattery = newValue
            case .chargerDisconnected: chargerDisconnected = newValue
            case .busyApp: busyApp = newValue
            case .driveHealth: driveHealth = newValue
            case .memoryPressure: memoryPressure = newValue
            case .batteryWarm: batteryWarm = newValue
            case .chargerConnected: chargerConnected = newValue
            }
        }
    }
    public var anyEnabled: Bool { AlertKind.allCases.contains { self[$0].enabled } }
    /// Heat 40–110 °C, disk 1 GB–1 TB and battery 5–50 %, each with a reset point
    /// on the safe side; one app at 50–400 % CPU, ready again lower down;
    /// memory pressure only at Warning for 5 minutes, ready again at Normal;
    /// battery warm only above 40 °C for 2 minutes, ready again below 38 °C;
    /// waits up to an hour; cooldown from a minute to a day.
    public var isValid: Bool {
        func valid(_ rule: AlertRule) -> Bool {
            [rule.threshold, rule.reset, rule.dwell].allSatisfy(\.isFinite) && (0...3_600).contains(rule.dwell)
        }
        guard version == 1, AlertKind.allCases.allSatisfy({ valid(self[$0]) }),
              cooldown.isFinite, (60...86_400).contains(cooldown) else { return false }
        return (40...110).contains(heat.threshold) && heat.reset >= 30 && heat.reset < heat.threshold
            && (1_000_000_000...1_000_000_000_000).contains(diskSpace.threshold)
            && diskSpace.reset > diskSpace.threshold && diskSpace.reset <= 2_000_000_000_000
            && (5...50).contains(lowBattery.threshold) && lowBattery.reset > lowBattery.threshold && lowBattery.reset <= 100
            && driveHealth.threshold == 0 && driveHealth.reset == 0 && driveHealth.dwell == 0
            && chargerDisconnected.threshold == 0 && chargerDisconnected.reset == 0 && chargerDisconnected.dwell == 0
            && chargerConnected.threshold == 0 && chargerConnected.reset == 0 && chargerConnected.dwell == 0
            && (50...400).contains(busyApp.threshold) && busyApp.reset >= 0 && busyApp.reset < busyApp.threshold
            && memoryPressure.threshold == 2 && memoryPressure.reset == 1 && memoryPressure.dwell == 300
            && batteryWarm.threshold == 40 && batteryWarm.reset == 38 && batteryWarm.dwell == 120
    }
}

/// What a fresh reading says, as the rules need it. nil means not known now.
public enum AlertReading: Equatable {
    /// Hottest CPU sensor, °C.
    case cpuTemperature(Double?)
    /// Bytes free on the startup disk.
    case freeSpace(Double?)
    /// A Mac without a battery, or an unknown one, reports nil for both.
    case battery(percent: Double?, onCharger: Bool?)
    /// Every running process's CPU use; nil when it couldn't be read.
    case processes([ProcessUse]?)
    /// macOS's memory pressure level (1 Normal, 2 Warning, 4 Critical) and swap in use, bytes.
    case memory(pressureLevel: Int32?, swapUsed: UInt64?)
    /// The battery's own temperature, °C, and whether it is actually charging
    /// (not merely on the charger) at that moment.
    case batteryWarm(celsius: Double?, charging: Bool?)
}

/// One process's CPU use at a reading.
public struct ProcessUse: Equatable {
    /// Tells two processes with the same name apart: the process id, or the app's
    /// group key when the app sums its processes (B7).
    public let id: String
    public let name: String
    /// Percent of one core; 100 is one full core.
    public let percent: Double
    public init(id: String, name: String, percent: Double) { self.id = id; self.name = name; self.percent = percent }
}

public struct AlertEvent: Equatable {
    /// Identifies this alert when its delivery result is reported back.
    public let id: UInt64
    public let kind: AlertKind
    /// The reading that fired it; nil for the charger rule.
    public let value: Double?
    public let rule: AlertRule
    /// The app it is about, for the Busy App rule.
    public let subject: String?
    public init(id: UInt64, kind: AlertKind, value: Double?, rule: AlertRule, subject: String? = nil) {
        self.id = id; self.kind = kind; self.value = value; self.rule = rule; self.subject = subject
    }
}

public enum NotificationPermission: Equatable {
    case notDetermined, authorized, denied
    /// This copy cannot post notifications at all (not running as an installed app).
    case unavailable
}

/// `sending` until macOS accepts or refuses the notification.
public enum AlertOutcome: Equatable { case sending, sent, muted, notPermitted, failed }
public enum AlertDeliveryResult: Equatable { case sent, notPermitted, failed }
public struct AlertRecord: Equatable {
    public let at: Date
    public let outcome: AlertOutcome
    public let value: Double?
    /// The app it was about, for the Busy App rule.
    public let subject: String?
    public init(at: Date, outcome: AlertOutcome, value: Double?, subject: String? = nil) {
        self.at = at; self.outcome = outcome; self.value = value; self.subject = subject
    }
}

public protocol AlertSink: AnyObject {
    func deliver(_ event: AlertEvent)
}

/// Turns fresh readings into at most one notification per rule crossing.
///
/// Waits and cooldowns are measured on the readings' own monotonic capture
/// times, so only readings that were actually taken count and changing the
/// wall clock changes nothing. A missing or stale reading, or a gap of more
/// than two reading intervals, restarts a wait; waking from sleep restarts
/// every wait and drops readings taken before it. After an alert, a rule is
/// ready again only once the value comes back past its reset point, and it
/// sends again only after the cooldown. Muted alerts, and alerts nothing could
/// show, count as that crossing's alert, so nothing is saved up for later.
///
/// B10: the notification permission no longer holds an alert back, because the
/// screen glow needs none; the sink reports what actually showed. The two charger
/// rules fire only on a real switch between two readings, so no cooldown holds
/// them (FR-007a).
public final class AlertEngine {
    private struct Track {
        var armed = true
        var since: Double?
        var lastCaptured: Double?
        var onCharger: Bool?
        /// Capture time of the last alert handed out for sending.
        var lastSentAt: Double?
        var last: AlertRecord?
        /// The alert whose delivery result is still awaited.
        var pending: UInt64?
        /// Memory pressure: swap in use at the reading that started the wait.
        var sinceSwap: UInt64?
        /// Memory pressure: since when it has stayed Normal after an alert.
        var normalSince: Double?
    }
    /// One process for the Busy App rule, keyed by its id.
    private struct AppTrack {
        let name: String
        var armed = true
        var since: Double?
        var lastSentAt: Double?
        /// Its latest alert sent out; only that alert's result counts.
        var alert: UInt64?
    }
    public private(set) var settings: AlertSettings
    /// Kept for the app's own decisions; it no longer gates the hand-out (B10).
    public var permission: NotificationPermission = .notDetermined
    public private(set) var mutedUntil: Date?
    private weak var sink: AlertSink?
    private let now: () -> Date
    private var tracks: [AlertKind: Track] = [:]
    private var apps: [String: AppTrack] = [:]
    /// Busy App alerts awaiting their delivery result, and the process each is about.
    private var pendingApps: [UInt64: String] = [:]
    private var wakeFloor = -Double.infinity
    private var nextID: UInt64 = 0

    /// Seconds memory pressure must stay Normal after an alert before it is ready again.
    public static let memoryRecovery: Double = 120
    /// The shortest gap that breaks memory readings' continuity. They come every
    /// 2 s, and a tick that slips (more likely when memory is short, or under App
    /// Nap) must not restart a 5-minute wait; readings up to 30 s apart still count.
    public static let memoryGapFloor: Double = 30
    /// The shortest gap that breaks battery-warm readings' continuity. They come
    /// with the sensors every 5 s, and a tick that slips must not restart a
    /// 2-minute wait; readings up to 30 s apart still count.
    public static let batteryWarmGapFloor: Double = 30

    public init(settings: AlertSettings = AlertSettings(), sink: AlertSink, now: @escaping () -> Date) {
        self.settings = settings.isValid ? settings : AlertSettings()
        self.sink = sink; self.now = now
    }
    /// A changed rule starts its wait over. A rule that already alerted still
    /// needs its reset point, and its cooldown still holds.
    @discardableResult public func apply(_ settings: AlertSettings) -> Bool {
        guard settings.isValid else { return false }
        for kind in AlertKind.allCases where settings[kind] != self.settings[kind] {
            let kept = tracks[kind] ?? Track()
            tracks[kind] = Track(armed: kept.armed, lastSentAt: kept.lastSentAt, last: kept.last, pending: kept.pending)
            if kind == .busyApp { restartAppWaits() }
        }
        self.settings = settings
        return true
    }
    /// `interval` is how often this reading is taken; more than two intervals
    /// between readings is a gap.
    public func observe(_ reading: AlertReading, capturedAt: Double, interval: Double) {
        guard capturedAt.isFinite, capturedAt >= wakeFloor else { return }
        let gap = interval.isFinite && interval > 0 ? 2 * interval : .infinity
        var outgoing: [AlertEvent] = []
        switch reading {
        case .cpuTemperature(let value): evaluate(.heat, value, at: capturedAt, gap: gap, &outgoing)
        case .freeSpace(let value): evaluate(.diskSpace, value, at: capturedAt, gap: gap, &outgoing)
        case .battery(let percent, let onCharger):
            evaluate(.lowBattery, percent, at: capturedAt, gap: gap, &outgoing)
            evaluateCharger(onCharger, at: capturedAt, gap: gap, &outgoing)
        case .processes(let uses): evaluateApps(uses, at: capturedAt, gap: gap, &outgoing)
        case .memory(let level, let swap):
            evaluateMemory(level, swap: swap, at: capturedAt, gap: max(gap, Self.memoryGapFloor), &outgoing)
        case .batteryWarm(let celsius, let charging):
            evaluateBatteryWarm(celsius, charging: charging, at: capturedAt, gap: max(gap, Self.batteryWarmGapFloor), &outgoing)
        }
        // State is stored before delivery, so a sink may report back at once.
        for event in outgoing { sink?.deliver(event) }
    }
    /// Enum evidence uses its own six-hour freshness and a fixed thirty-minute
    /// cooldown. Unknown evidence never re-arms a consumed failure episode.
    public func observeDriveHealth(_ sample: DiskHealthSnapshot, at time: Double) {
        guard active(.driveHealth), sample.isFresh(at: time), sample.capturedAt >= wakeFloor else { return }
        var track = tracks[.driveHealth] ?? Track()
        guard advance(&track, to: sample.capturedAt, gap: .infinity).fresh else { return }
        var outgoing: [AlertEvent] = []
        if sample.result.state == .verified, sample.result.stores.allSatisfy({ $0.state == .verified }) {
            track.armed = true
        } else if sample.result.state == .failing, track.armed {
            // Consume this episode even if the previous sent alert's cooldown
            // prevents delivery. Only a later fresh Verified may re-arm it.
            track.armed = false
            let cooling = track.lastSentAt.map { time - $0 < 1_800 } ?? false
            if !cooling {
                fire(.driveHealth, value: nil, rule: settings.driveHealth, at: time, track: &track, &outgoing)
            }
        }
        tracks[.driveHealth] = track
        for event in outgoing { sink?.deliver(event) }
    }

    /// What macOS did with a delivered alert. Only `sent` keeps the cooldown.
    public func report(_ id: UInt64, _ result: AlertDeliveryResult) {
        if let app = pendingApps.removeValue(forKey: id), result != .sent, apps[app]?.alert == id { apps[app]?.lastSentAt = nil }
        guard let kind = AlertKind.allCases.first(where: { tracks[$0]?.pending == id }),
              var track = tracks[kind], let last = track.last else { return }
        track.pending = nil
        let outcome: AlertOutcome
        switch result {
        case .sent: outcome = .sent
        case .notPermitted: outcome = .notPermitted; track.lastSentAt = nil
        case .failed: outcome = .failed; track.lastSentAt = nil
        }
        track.last = AlertRecord(at: last.at, outcome: outcome, value: last.value, subject: last.subject)
        tracks[kind] = track
    }
    /// `uptime` is the same monotonic clock the readings are captured on.
    public func wake(at uptime: Double) {
        guard uptime.isFinite else { return }
        wakeFloor = max(wakeFloor, uptime)
        for kind in AlertKind.allCases {
            tracks[kind, default: Track()].since = nil
            tracks[kind, default: Track()].onCharger = nil
            tracks[kind, default: Track()].normalSince = nil
        }
        restartAppWaits()
    }
    public func mute(until: Date) { mutedUntil = until }
    public func unmute() { mutedUntil = nil }
    public var isMuted: Bool { mutedUntil.map { now() < $0 } ?? false }
    public func last(_ kind: AlertKind) -> AlertRecord? { tracks[kind]?.last }

    /// Only a reading newer than the last one counts; a gap breaks continuity.
    private func advance(_ track: inout Track, to time: Double, gap: Double) -> (fresh: Bool, continuous: Bool) {
        guard let last = track.lastCaptured else { track.lastCaptured = time; return (true, false) }
        guard time > last else { return (false, false) }
        track.lastCaptured = time
        return (true, time - last <= gap)
    }
    private func evaluate(_ kind: AlertKind, _ value: Double?, at time: Double, gap: Double, _ outgoing: inout [AlertEvent]) {
        let rule = settings[kind]
        guard active(kind) else { return }
        var track = tracks[kind] ?? Track()
        defer { tracks[kind] = track }
        // Missing or stale invalidates the wait even when it repeats an old capture time.
        guard let value, value.isFinite else { track.since = nil; _ = advance(&track, to: time, gap: gap); return }
        let step = advance(&track, to: time, gap: gap)
        guard step.fresh else { return }
        if !step.continuous { track.since = nil }
        let above = kind == .heat
        let past = above ? value > rule.threshold : value < rule.threshold
        let recovered = above ? value < rule.reset : value > rule.reset
        guard track.armed else {
            if recovered { track.armed = true; track.since = nil }
            return
        }
        guard past else { track.since = nil; return }
        let since = track.since ?? time
        track.since = since
        guard time - since >= rule.dwell, !coolingDown(track, at: time) else { return }
        fire(kind, value: value, rule: rule, at: time, track: &track, &outgoing)
    }
    /// Both charger rules read one battery reading, remembered on the disconnected
    /// rule's track while either rule may run. Each fires only on a switch seen
    /// between two continuous readings, so no cooldown holds it (FR-007a), and each
    /// keeps its own record. Changing the disconnected rule restarts that memory, like
    /// any changed rule's wait, so the next switch needs two readings again.
    private func evaluateCharger(_ onCharger: Bool?, at time: Double, gap: Double, _ outgoing: inout [AlertEvent]) {
        guard active(.chargerDisconnected) || active(.chargerConnected) else { return }
        var reading = tracks[.chargerDisconnected] ?? Track()
        let previous: Bool?
        if let onCharger {
            let step = advance(&reading, to: time, gap: gap)
            guard step.fresh else { return }
            previous = step.continuous ? reading.onCharger : nil
        } else {
            _ = advance(&reading, to: time, gap: gap)
            previous = nil
        }
        reading.onCharger = onCharger
        tracks[.chargerDisconnected] = reading
        guard let previous, let onCharger, previous != onCharger else { return }
        let kind: AlertKind = onCharger ? .chargerConnected : .chargerDisconnected
        guard active(kind) else { return }
        var track = tracks[kind] ?? Track()
        fire(kind, value: nil, rule: settings[kind], at: time, track: &track, &outgoing)
        tracks[kind] = track
    }
    /// Fires after `dwell` seconds at the pressure level `threshold` or worse. After
    /// an alert it is ready again only once the level has stayed at `reset` or better
    /// for `memoryRecovery` seconds; a missing reading, a gap (over `memoryGapFloor`
    /// and over two intervals) or waking restarts both waits. The alert's value is
    /// how much swap grew during the wait.
    private func evaluateMemory(_ level: Int32?, swap: UInt64?, at time: Double, gap: Double, _ outgoing: inout [AlertEvent]) {
        let rule = settings.memoryPressure
        guard active(.memoryPressure) else { return }
        var track = tracks[.memoryPressure] ?? Track()
        defer { tracks[.memoryPressure] = track }
        guard let level else {
            track.since = nil; track.normalSince = nil
            _ = advance(&track, to: time, gap: gap)
            return
        }
        let step = advance(&track, to: time, gap: gap)
        guard step.fresh else { return }
        if !step.continuous { track.since = nil; track.normalSince = nil }
        guard track.armed else {
            guard Double(level) <= rule.reset else { track.normalSince = nil; return }
            let normalSince = track.normalSince ?? time
            track.normalSince = normalSince
            if time - normalSince >= Self.memoryRecovery { track.armed = true; track.normalSince = nil; track.since = nil }
            return
        }
        guard Double(level) >= rule.threshold else { track.since = nil; return }
        if track.since == nil { track.since = time; track.sinceSwap = swap }
        guard let since = track.since, time - since >= rule.dwell, !coolingDown(track, at: time) else { return }
        // Swap that shrank counts as no growth; unknown at either end is unknown.
        let growth = track.sinceSwap.flatMap { start in swap.map { $0 > start ? Double($0 - start) : 0 } }
        fire(.memoryPressure, value: growth, rule: rule, at: time, track: &track, &outgoing)
    }
    /// Fires after `dwell` seconds above `threshold` °C while charging. Not charging,
    /// unknown charging, a missing temperature, a gap (over `batteryWarmGapFloor`
    /// and over two intervals) or waking restarts the wait. After an alert it is
    /// ready again only on a reading below `reset` while charging; missing data
    /// never re-arms it. The alert's value is the battery temperature.
    private func evaluateBatteryWarm(_ celsius: Double?, charging: Bool?, at time: Double, gap: Double,
                                     _ outgoing: inout [AlertEvent]) {
        let rule = settings.batteryWarm
        guard active(.batteryWarm) else { return }
        var track = tracks[.batteryWarm] ?? Track()
        defer { tracks[.batteryWarm] = track }
        // Missing or stale invalidates the wait even when it repeats an old capture time.
        guard let celsius, celsius.isFinite, let charging else {
            track.since = nil
            _ = advance(&track, to: time, gap: gap)
            return
        }
        let step = advance(&track, to: time, gap: gap)
        guard step.fresh else { return }
        if !step.continuous { track.since = nil }
        guard track.armed else {
            if charging, celsius < rule.reset { track.armed = true; track.since = nil }
            return
        }
        guard charging, celsius > rule.threshold else { track.since = nil; return }
        let since = track.since ?? time
        track.since = since
        guard time - since >= rule.dwell, !coolingDown(track, at: time) else { return }
        fire(.batteryWarm, value: celsius, rule: rule, at: time, track: &track, &outgoing)
    }
    /// Each process waits, alerts and cools down on its own. A process missing
    /// from a reading is quiet, and one whose id now names another program is new.
    /// At most one alert per reading, the busiest ready process first; the next
    /// one waits for the next reading.
    private func evaluateApps(_ uses: [ProcessUse]?, at time: Double, gap: Double, _ outgoing: inout [AlertEvent]) {
        let rule = settings.busyApp
        guard active(.busyApp) else { return }
        var track = tracks[.busyApp] ?? Track()
        defer { tracks[.busyApp] = track }
        guard let uses else { restartAppWaits(); _ = advance(&track, to: time, gap: gap); return }
        let step = advance(&track, to: time, gap: gap)
        guard step.fresh else { return }
        if !step.continuous { restartAppWaits() }
        var seen = Set<String>()
        var ready: [ProcessUse] = []
        for use in uses where use.percent.isFinite && seen.insert(use.id).inserted {
            var app = apps[use.id].flatMap { $0.name == use.name ? $0 : nil } ?? AppTrack(name: use.name)
            defer { apps[use.id] = app }
            guard app.armed else {
                if use.percent < rule.reset { app.armed = true; app.since = nil }
                continue
            }
            guard use.percent > rule.threshold else { app.since = nil; continue }
            let since = app.since ?? time
            app.since = since
            if time - since >= rule.dwell, !coolingDown(app.lastSentAt, at: time) { ready.append(use) }
        }
        for (id, app) in apps where !seen.contains(id) {
            // Kept only while its cooldown still matters.
            if coolingDown(app.lastSentAt, at: time) { apps[id]?.armed = true; apps[id]?.since = nil } else { apps[id] = nil }
        }
        pendingApps = pendingApps.filter { apps[$0.value] != nil }
        guard let busiest = ready.max(by: { $0.percent < $1.percent }), var app = apps[busiest.id] else { return }
        let sent = fire(.busyApp, value: busiest.percent, rule: rule, at: time, subject: busiest.name, track: &track, &outgoing)
        app.armed = false
        app.since = nil
        if let sent { app.lastSentAt = time; app.alert = sent; pendingApps[sent] = busiest.id }
        apps[busiest.id] = app
    }
    private func restartAppWaits() {
        for id in apps.keys { apps[id]?.since = nil }
    }
    private func active(_ kind: AlertKind) -> Bool { settings[kind].enabled }
    private func coolingDown(_ track: Track, at time: Double) -> Bool { coolingDown(track.lastSentAt, at: time) }
    private func coolingDown(_ sent: Double?, at time: Double) -> Bool {
        guard let sent else { return false }
        return time - sent < settings.cooldown
    }
    /// Returns the alert's id when it was handed out for sending.
    @discardableResult
    private func fire(_ kind: AlertKind, value: Double?, rule: AlertRule, at time: Double, subject: String? = nil,
                      track: inout Track, _ outgoing: inout [AlertEvent]) -> UInt64? {
        track.armed = false
        track.since = nil
        track.pending = nil
        let outcome: AlertOutcome
        if isMuted { outcome = .muted }
        else if sink == nil { outcome = .notPermitted }
        else { outcome = .sending }
        track.last = AlertRecord(at: now(), outcome: outcome, value: value, subject: subject)
        guard outcome == .sending else { return nil }
        nextID &+= 1
        track.pending = nextID
        track.lastSentAt = time
        outgoing.append(AlertEvent(id: nextID, kind: kind, value: value, rule: rule, subject: subject))
        return nextID
    }
}

public protocol AlertSettingsPersistence: AnyObject {
    func load() throws -> Data?
    func save(_ data: Data) throws
}
public enum AlertSettingsFailure: Error, Equatable { case invalid, unsupported, persistence }

/// Saved alert settings. Unreadable settings start from the defaults (every rule off
/// but the glow-only Charger Connected); settings from a newer version are kept
/// untouched and refuse changes.
public final class AlertSettingsStore {
    public private(set) var settings = AlertSettings()
    public private(set) var readOnly = false
    private let persistence: AlertSettingsPersistence
    public init(persistence: AlertSettingsPersistence) { self.persistence = persistence }
    /// Never writes. Missing or unreadable settings mean the defaults.
    public func open() {
        settings = AlertSettings(); readOnly = false
        guard let bytes = try? persistence.load() else { return }
        let object = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any]
        if let version = object?["version"] as? Int, version != 1 { readOnly = true; return }
        if let saved = try? JSONDecoder().decode(AlertSettings.self, from: bytes), saved.isValid { settings = saved }
    }
    public func save(_ settings: AlertSettings) throws {
        guard !readOnly else { throw AlertSettingsFailure.unsupported }
        guard settings.isValid else { throw AlertSettingsFailure.invalid }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        guard let bytes = try? encoder.encode(settings) else { throw AlertSettingsFailure.invalid }
        do { try persistence.save(bytes) } catch { throw AlertSettingsFailure.persistence }
        self.settings = settings
    }
}

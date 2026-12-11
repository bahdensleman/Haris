import Foundation
import BatteryBarCore
import BatteryBarPlatform

/// Owns the alert rules for the running app: reads only what enabled rules
/// need from the shared runtime, asks for notification permission when a rule
/// with a notification is turned on, and shows what the rules decide as a screen
/// glow (B10) and a notification.
final class AlertsController: AlertSink {
    private let runtime: MenuMonitoringRuntime
    private let store: AlertSettingsStore
    private let notifications: NotificationService
    private let clock: () -> Double
    private let temperatureUnit: () -> String
    private lazy var engine = AlertEngine(sink: self, now: now)
    private let now: () -> Date
    private(set) var permission: NotificationPermission = .notDetermined
    private var diskHealth: DiskHealthController?
    private var healthObserver: UUID?
    private var healthActive = false
    private var healthFloor: UInt64 = 0
    func bindDiskHealth(_ health: DiskHealthController) {
        if let healthObserver { diskHealth?.removeObserver(healthObserver) }
        diskHealth?.demand(.alert, active: false)
        diskHealth = health; healthActive = false; healthFloor = 0
        healthObserver = health.observe { [weak self] sample, sequence in
            guard let self, !self.stopped, self.healthActive,
                  self.settings.driveHealth.enabled, sequence > self.healthFloor else { return }
            let before = self.records
            self.engine.observeDriveHealth(sample, at: self.clock())
            if before != self.records { self.changed() }
        }
        if started, !stopped { resubscribe() }
    }
    private func updateHealthDemand() {
        let wanted = !stopped && engine.settings.driveHealth.enabled
        if healthActive && !wanted { healthFloor = diskHealth?.readSequence ?? healthFloor }
        healthActive = wanted
        diskHealth?.demand(.alert, active: wanted)
    }

    /// Reads every process's CPU use for the Busy App rule. It has no default, so the live
    /// app cannot drop the sampler that names apps like the lists unseen (B7, Issue #478).
    private let processes: ProcessSampler
    /// Starts a repeating check; returns how to stop it.
    private let every: (Double, @escaping () -> Void) -> () -> Void

    init(runtime: MenuMonitoringRuntime, store: AlertSettingsStore, notifications: NotificationService,
         clock: @escaping () -> Double, now: @escaping () -> Date = Date.init,
         temperatureUnit: @escaping () -> String = { "celsius" },
         processes: ProcessSampler,
         glow: GlowService? = nil, reduceMotion: @escaping () -> Bool = { false },
         every: @escaping (Double, @escaping () -> Void) -> () -> Void = AlertsController.repeating) {
        self.runtime = runtime; self.store = store; self.notifications = notifications
        self.clock = clock; self.now = now; self.temperatureUnit = temperatureUnit
        self.processes = processes; self.glow = glow; self.reduceMotion = reduceMotion; self.every = every
    }
    /// Shows the screen glow; nil shows none.
    private let glow: GlowService?
    private let reduceMotion: () -> Bool
    /// How often the Busy App rule looks at the processes.
    static let busyInterval: Double = 60
    static func repeating(_ seconds: Double, _ tick: @escaping () -> Void) -> () -> Void {
        let timer = Timer.scheduledTimer(withTimeInterval: seconds, repeats: true) { _ in tick() }
        timer.tolerance = seconds / 6
        return { timer.invalidate() }
    }
    var settings: AlertSettings { engine.settings }
    /// Whether this Mac is known not to report a battery temperature: no battery
    /// at all, or a working sensor reader that has never reported one in this run.
    /// A failed reader, or one missed reading after a temperature was seen, is
    /// not an absence. False until a reading says so, and again once a battery
    /// temperature is seen.
    private(set) var batteryTemperatureUnavailable = false
    /// A battery temperature has been seen since launch.
    private var batteryTemperatureSeen = false
    var isMuted: Bool { engine.isMuted }
    var mutedUntil: Date? { engine.mutedUntil }
    func last(_ kind: AlertKind) -> AlertRecord? { engine.last(kind) }
    /// Saved settings from a newer version: shown, never changed.
    var readOnly: Bool { store.readOnly }
    private var observers: [UInt64: () -> Void] = [:]
    private var nextObserver: UInt64 = 0
    /// Called after any change the page shows: rules, permission, mute or an alert.
    @discardableResult func observe(_ handler: @escaping () -> Void) -> UInt64 {
        nextObserver &+= 1
        observers[nextObserver] = handler
        return nextObserver
    }
    func removeObserver(_ token: UInt64) { observers.removeValue(forKey: token) }
    /// How many pages follow the alerts now; a page that is left must stop following.
    var observerCount: Int { observers.count }
    private func changed() {
        guard !stopped else { return }
        for handler in Array(observers.values) { handler() }
    }
    private var records: [AlertRecord?] { AlertKind.allCases.map(engine.last) }

    private var tokens: [ModuleCategory: UInt64] = [:]
    /// What the enabled rules read right now.
    var reading: Set<ModuleCategory> { Set(tokens.keys) }
    private var started = false
    private var stopped = false
    private var requesting = false
    /// A check asked for while the prompt is open, run after the owner answers.
    private var checkAfterPrompt = false
    /// Only the newest permission check or request may set the state.
    private var permissionTurn: UInt64 = 0
    private var batteryPercent: Double?
    /// The Battery Warm rule's latest charging state and its capture time, joined
    /// to each sensors reading. Kept only while the rule may run.
    private var charging: (value: Bool, capturedAt: Double)?
    /// Charge readings taken before the last wake (on `clock`) are not kept.
    private var chargingFloor = -Double.infinity
    /// Stops the Busy App rule's repeating check while it runs.
    private var stopBusyCheck: (() -> Void)?
    /// Only an answer to the newest Busy App check counts.
    private var busyTurn: UInt64 = 0
    /// A `ps` is running, whether or not its answer still counts.
    private var checkingProcesses = false

    /// Loads the saved rules and the current permission. Never asks for permission.
    func start() {
        guard !started, !stopped else { return }
        started = true
        store.open()
        engine.apply(store.settings)
        refreshPermission()
        resubscribe()
    }
    /// Saves first; a refused or failed save changes nothing. Turning on a rule with a
    /// notification asks macOS for permission while macOS has not been asked yet.
    func update(_ settings: AlertSettings) throws {
        guard !stopped else { return }
        let before = engine.settings
        try store.save(settings)
        engine.apply(settings)
        resubscribe()
        defer { changed() }
        // A glow needs no permission: only a rule with a notification asks.
        let turnedOn = AlertKind.allCases.contains { $0.hasNotification && settings[$0].enabled && !before[$0].enabled }
        guard turnedOn, permission == .notDetermined, !requesting else { return }
        requesting = true
        let turn = nextPermissionTurn()
        notifications.requestPermission { [weak self] answer in
            guard let self else { return }
            self.requesting = false
            self.answer(answer, turn: turn)
            if self.checkAfterPrompt { self.checkAfterPrompt = false; self.refreshPermission() }
        }
    }
    func mute(for seconds: Double) {
        guard !stopped, seconds.isFinite, seconds > 0 else { return }
        engine.mute(until: now().addingTimeInterval(seconds))
        changed()
    }
    func unmute() {
        engine.unmute()
        changed()
    }
    /// Re-reads the permission (for example after System Settings); never asks.
    /// While the permission prompt is open, the check waits for the owner's answer.
    func refreshPermission() {
        guard !stopped else { return }
        guard !requesting else { checkAfterPrompt = true; return }
        let turn = nextPermissionTurn()
        notifications.permission { [weak self] in self?.answer($0, turn: turn) }
    }
    /// Readings taken before this moment no longer count.
    func wake() {
        guard !stopped else { return }
        healthFloor = diskHealth?.readSequence ?? healthFloor
        engine.wake(at: clock())
        // A charging state from before sleep cannot carry a wait past waking,
        // even one that arrives after it.
        charging = nil
        chargingFloor = max(chargingFloor, clock())
    }
    func shutdown() {
        guard !stopped else { return }
        stopped = true
        healthActive = false
        diskHealth?.demand(.alert, active: false)
        if let healthObserver { diskHealth?.removeObserver(healthObserver) }
        healthObserver = nil
        stopProcessCheck()
        glow?.hideAll()
        for token in tokens.values { runtime.unsubscribe(token) }
        tokens.removeAll()
        observers.removeAll()
    }
    private func nextPermissionTurn() -> UInt64 {
        permissionTurn &+= 1
        return permissionTurn
    }
    private func answer(_ value: NotificationPermission, turn: UInt64) {
        guard turn == permissionTurn else { return }
        setPermission(value)
    }
    private func setPermission(_ value: NotificationPermission) {
        guard !stopped else { return }
        permission = value
        engine.permission = value
        changed()
    }

    /// Each enabled rule reads one source, whether or not its menu bar item is shown.
    private func resubscribe() {
        updateHealthDemand()
        var wanted: [ModuleCategory: SourceID] = [:]
        let rules = engine.settings
        if rules.heat.enabled { wanted[.sensors] = .sensors }
        if rules.diskSpace.enabled { wanted[.disk] = .diskCapacity }
        if rules.lowBattery.enabled { wanted[.battery] = .batteryCharge }
        // Battery Warm joins the battery's temperature to whether it charges.
        if rules.batteryWarm.enabled { wanted[.sensors] = .sensors; wanted[.battery] = .batteryCharge }
        if rules.chargerConnected.enabled || rules.chargerDisconnected.enabled { wanted[.battery] = .batteryCharge }
        // Turned off: a kept charging state cannot resume an old wait later.
        if !warmActive { charging = nil }
        if rules.memoryPressure.enabled { wanted[.ram] = .memoryFast }
        for (category, token) in tokens where wanted[category] == nil {
            runtime.unsubscribe(token)
            tokens.removeValue(forKey: category)
        }
        for (category, source) in wanted where tokens[category] == nil {
            tokens[category] = runtime.subscribe(category: category, sources: [source]) { [weak self] frames in
                self?.receive(frames)
            }
        }
        let busy = rules.busyApp.enabled
        if busy, stopBusyCheck == nil {
            stopBusyCheck = every(Self.busyInterval) { [weak self] in self?.checkProcesses() }
            checkProcesses()
        } else if !busy {
            stopProcessCheck()
        }
    }
    /// One `ps` at a time, even across a stop and start; a slow one skips the next tick.
    private func checkProcesses() {
        guard !stopped, !checkingProcesses else { return }
        checkingProcesses = true
        let turn = busyTurn
        processes.sample { [weak self] uses, time in
            guard let self else { return }
            self.checkingProcesses = false
            guard turn == self.busyTurn else {
                // A check started while this old one ran looks now.
                if self.stopBusyCheck != nil { self.checkProcesses() }
                return
            }
            guard !self.stopped, self.engine.settings.busyApp.enabled else { return }
            let before = self.records
            self.engine.observe(.processes(uses), capturedAt: time, interval: Self.busyInterval)
            if self.records != before { self.changed() }
        }
    }
    /// The Battery Warm rule is on.
    private var warmActive: Bool { engine.settings.batteryWarm.enabled }
    /// Answers still on their way count for nothing.
    private func stopProcessCheck() {
        stopBusyCheck?()
        stopBusyCheck = nil
        busyTurn &+= 1
    }
    private func receive(_ frames: [MonitoringDelivery]) {
        guard !stopped else { return }
        let before = records, unavailable = batteryTemperatureUnavailable
        defer { if records != before || batteryTemperatureUnavailable != unavailable { changed() } }
        for frame in frames {
            let interval = runtime.effectiveInterval(frame.source)
            for detail in frame.details {
                if let reading = reading(detail) { engine.observe(reading, capturedAt: detail.capturedAt, interval: interval) }
                if let warm = warmReading(detail) { engine.observe(warm, capturedAt: detail.capturedAt, interval: interval) }
            }
        }
    }
    /// Battery Warm: keeps the latest charging state from the charge reading, and
    /// turns each sensors reading into the battery's temperature joined to it.
    /// Only `charging` counts, never the power source: on the charger but not
    /// charging is not charging. The CPU heat rule keeps its own reading.
    private func warmReading(_ detail: DetailSample) -> AlertReading? {
        var value: ModuleDetail?
        if case .available(let available) = detail.state { value = available }
        switch detail.kind {
        case .batteryCharge:
            var battery: BatteryChargeDetail?
            if case .batteryCharge(let available)? = value { battery = available }
            if battery?.presence == .absent { batteryTemperatureUnavailable = true }
            guard warmActive, detail.capturedAt >= chargingFloor else { return nil }
            guard let battery, battery.presence == .present, let state = battery.charging else {
                // Unreadable, absent or unknown: nothing to join until the next reading.
                charging = nil
                return nil
            }
            // An older capture arriving late never replaces a newer one.
            if let kept = charging, detail.capturedAt < kept.capturedAt { return nil }
            charging = (state, detail.capturedAt)
            return nil
        case .sensors:
            var celsius: Double?
            if case .sensors(let sensors)? = value {
                celsius = sensors.battery?.value
                if celsius != nil {
                    batteryTemperatureSeen = true
                    batteryTemperatureUnavailable = false
                } else if sensors.hidCapability == .available, !batteryTemperatureSeen {
                    batteryTemperatureUnavailable = true
                }
            }
            guard warmActive else { return nil }
            // The runtime already hands on a charge reading older than two of its
            // intervals as stale, which counts as missing here; this own age check
            // is a cheap defence should that ever change.
            let limit = 2 * runtime.effectiveInterval(.batteryCharge)
            let joined = charging.flatMap { abs(detail.capturedAt - $0.capturedAt) <= limit ? $0.value : nil }
            return .batteryWarm(celsius: celsius, charging: joined)
        default:
            return nil
        }
    }
    /// Only an available reading has values; anything else is missing.
    private func reading(_ detail: DetailSample) -> AlertReading? {
        var value: ModuleDetail?
        if case .available(let available) = detail.state { value = available }
        switch detail.kind {
        case .sensors:
            guard case .sensors(let sensors)? = value else { return .cpuTemperature(nil) }
            return .cpuTemperature(sensors.cpuMaximum?.value)
        case .diskCapacity:
            guard case .diskCapacity(let disk)? = value else { return .freeSpace(nil) }
            return .freeSpace(Double(disk.free))
        case .batteryCharge:
            guard case .batteryCharge(let battery)? = value, battery.presence == .present else {
                batteryPercent = nil
                return .battery(percent: nil, onCharger: nil)
            }
            batteryPercent = battery.chargePercent?.value
            return .battery(percent: battery.chargePercent?.value, onCharger: battery.powerSource.map { $0 == .adapter })
        case .memory:
            guard case .memory(let memory)? = value else { return .memory(pressureLevel: nil, swapUsed: nil) }
            return .memory(pressureLevel: memory.pressureLevel, swapUsed: memory.swap?.used)
        default:
            return nil
        }
    }

    // MARK: - AlertSink

    /// The glow shows first and needs no permission. The notification follows when the
    /// alert has one and macOS allows it. One result is reported: shown when either
    /// channel showed, which starts the cooldown as a sent notification always did.
    func deliver(_ event: AlertEvent) {
        let plan = GlowPolicy.plan(for: event.kind, settings: engine.settings.glow, reduceMotion: reduceMotion())
        let shown = plan.map { glow?.show($0) ?? false } ?? false
        guard permission == .authorized, let text = text(event) else {
            engine.report(event.id, shown ? .sent : .notPermitted)
            return
        }
        notifications.post(identifier: "batterybar.alert.\(event.kind.rawValue)", title: text.title, body: text.body) { [weak self] result in
            guard let self, !self.stopped else { return }
            switch result {
            case .sent: self.engine.report(event.id, .sent)
            case .failed: self.engine.report(event.id, shown ? .sent : .failed)
            case .notPermitted:
                // The refusal may be older than what macOS says now: ask again, never assume.
                self.engine.report(event.id, shown ? .sent : .notPermitted)
                self.refreshPermission()
            }
            self.changed()
        }
    }
    /// The notification's words, or nil for an alert that only glows.
    private func text(_ event: AlertEvent) -> (title: String, body: String)? {
        let title: String, body: String
        switch event.kind {
        case .heat:
            let limit = temperature(event.rule.threshold), current = event.value.map(temperature)
            let held = event.rule.dwell > 0 ? "has been above \(limit) for \(duration(event.rule.dwell))" : "is above \(limit)"
            title = "CPU is hot"
            body = "CPU temperature \(held)." + (current.map { " Now \($0)." } ?? "")
        case .diskSpace:
            title = "Startup disk is almost full"
            body = "Less than \(gigabytes(event.rule.threshold)) free." + (event.value.map { " Now \(gigabytes($0)) free." } ?? "")
        case .lowBattery:
            title = "Battery is low"
            body = "Battery is below \(percent(event.rule.threshold))." + (event.value.map { " Now \(percent($0))." } ?? "")
        case .chargerDisconnected:
            title = "Charger disconnected"
            body = "Your Mac is running on battery." + (batteryPercent.map { " Charge: \(percent($0))." } ?? "")
        case .driveHealth:
            title = "Startup drive reports a failure"
            body = "Back up your files now. Haris read this from the drive's own S.M.A.R.T. check."
        case .busyApp:
            title = "Busy App"
            let held = event.rule.dwell > 0 ? " for \(duration(event.rule.dwell))" : ""
            body = "\(event.subject ?? "An app") has used \(event.value.map(percent) ?? percent(event.rule.threshold)) CPU\(held)."
        case .memoryPressure:
            title = "Memory pressure is high"
            // Growth under 0.1 GB is too small to mention.
            let swap = event.value.flatMap { $0 >= 100_000_000 ? " Swap grew by \(gigabytes($0))." : nil } ?? ""
            body = "Your Mac has been short of memory for \(duration(event.rule.dwell)).\(swap) Closing apps you don't need can help."
        case .batteryWarm:
            // A reminder with a modest suggestion; never a diagnosis.
            title = "Battery warm while charging"
            let now = event.value.map { "at \(temperature($0))" } ?? "warm"
            body = "The battery is \(now) while it charges. Letting your Mac cool down can help, for example by closing heavy apps."
        case .chargerConnected:
            // Glow only (B10): it never posts a notification.
            return nil
        }
        return (title, body)
    }
    private func temperature(_ celsius: Double) -> String { AlertText.temperature(celsius, unit: temperatureUnit()) }
    private func gigabytes(_ bytes: Double) -> String { AlertText.gigabytes(bytes) }
    private func percent(_ value: Double) -> String { AlertText.percent(value) }
    private func duration(_ seconds: Double) -> String { AlertText.duration(seconds) }
}

/// Numbers as notifications and the Alerts page write them. `decimals` is the
/// most shown; trailing zeros are dropped, so 90.0 reads "90".
enum AlertText {
    static func number(_ value: Double, decimals: Int) -> String {
        var text = String(format: "%.\(max(0, decimals))f", value)
        if text.contains(".") {
            while text.hasSuffix("0") { text.removeLast() }
            if text.hasSuffix(".") { text.removeLast() }
        }
        return text == "-0" ? "0" : text
    }
    /// One decimal only when needed, so 90.4 °C never reads as "90 °C" next to "above 90 °C".
    static func oneDecimal(_ value: Double) -> String { number(value, decimals: 1) }
    static func temperature(_ celsius: Double, unit: String, decimals: Int = 1) -> String {
        unit == "fahrenheit" ? "\(number(celsius * 9 / 5 + 32, decimals: decimals)) °F" : "\(number(celsius, decimals: decimals)) °C"
    }
    static func gigabytes(_ bytes: Double, decimals: Int = 1) -> String { "\(number(bytes / 1e9, decimals: decimals)) GB" }
    static func percent(_ value: Double, decimals: Int = 0) -> String { "\(number(value, decimals: decimals))%" }
    static func duration(_ seconds: Double, decimals: Int = 0) -> String {
        guard seconds.truncatingRemainder(dividingBy: 60) == 0 else { return "\(number(seconds, decimals: decimals)) seconds" }
        let minutes = Int(seconds / 60)
        return minutes == 1 ? "1 minute" : "\(minutes) minutes"
    }
}

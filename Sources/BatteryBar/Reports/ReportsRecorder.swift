import Foundation
import BatteryBarCore
import BatteryBarPlatform

enum ReportsFailure: Error, Equatable {
    /// Saved by a newer version, or the saved history couldn't be read.
    case readOnly
    case persistence
}

/// Keeps the Reports history for the running app: reads charge, CPU, memory,
/// temperature and battery health from the shared runtime, whether or not their
/// menu bar items are shown, and saves one point every `interval` on this Mac.
final class ReportsRecorder {
    static let interval: TimeInterval = 300
    static let keptDays = 30

    private(set) var history = ReportsHistory()
    /// Saved by a newer BatteryBar version: shown, never changed.
    private(set) var readOnly = false
    /// The saved history couldn't be read, so nothing is saved over it until it is cleared.
    private(set) var loadFailed = false
    /// The last save didn't happen; what was recorded stays in memory.
    private(set) var saveFailed = false

    private let runtime: MenuMonitoringRuntime
    private let persistence: ReportsPersistence
    private let now: () -> Date
    private let calendar: Calendar
    private let every: (TimeInterval, @escaping () -> Void) -> (() -> Void)

    /// The readings since the last point.
    private struct Pending {
        var cpu: [Double] = []
        var memory: [Double] = []
        var temperature: Double?
        var charge: Double?
        var charging: Bool?
        var onCharger: Bool?
        var plugIns = 0
        var hasReading: Bool { !cpu.isEmpty || !memory.isEmpty || temperature != nil || charge != nil || onCharger != nil }
    }
    private var pending = Pending()
    /// Health is read once a day (and after wake or a refresh), so the latest one
    /// carries over between points, but only within the day it was read.
    private var latestHealth: (day: Date, capacity: Double?, cycles: Int?, capacityAt: Date?, cyclesAt: Date?)?
    /// The charger state of the last reading, to count each time it is connected.
    private var lastOnCharger: Bool?
    /// The next point follows a start or a wake, so it is never joined to the one before.
    private var resumeNext = true
    /// The last receipt counted per source; a delivery seen again isn't counted twice.
    private var counted: [SourceID: (generation: UInt64, acquisition: UInt64)] = [:]
    private var tokens: [UInt64] = []
    private var stopTimer: (() -> Void)?
    private var started = false
    private var stopped = false
    private var observers: [UInt64: () -> Void] = [:]
    private var nextObserver: UInt64 = 0

    init(runtime: MenuMonitoringRuntime, persistence: ReportsPersistence,
         now: @escaping () -> Date = Date.init, calendar: Calendar = .current,
         every: @escaping (TimeInterval, @escaping () -> Void) -> (() -> Void) = ReportsRecorder.repeating) {
        self.runtime = runtime; self.persistence = persistence
        self.now = now; self.calendar = calendar; self.every = every
    }

    /// A main-run-loop timer; the returned closure stops it.
    static func repeating(_ seconds: TimeInterval, _ tick: @escaping () -> Void) -> (() -> Void) {
        let timer = Timer(timeInterval: seconds, repeats: true) { _ in tick() }
        timer.tolerance = 10
        RunLoop.main.add(timer, forMode: .common)
        return { timer.invalidate() }
    }

    /// Called after a new point and after the history is cleared.
    @discardableResult func observe(_ handler: @escaping () -> Void) -> UInt64 {
        nextObserver &+= 1
        observers[nextObserver] = handler
        return nextObserver
    }
    func removeObserver(_ token: UInt64) { observers.removeValue(forKey: token) }
    var observerCount: Int { observers.count }
    private func changed() {
        for handler in Array(observers.values) { handler() }
    }

    /// Calendar days with at least one point.
    var daysRecorded: Int { Set(history.points.map { calendar.startOfDay(for: $0.at) }).count }

    /// Loads the saved history and starts reading and recording.
    func start() {
        guard !started, !stopped else { return }
        started = true
        load()
        // A history that is only shown, or couldn't be read, isn't recorded into.
        if !readOnly && !loadFailed { begin() }
    }

    private func begin() {
        resumeNext = true
        let wanted: [(ModuleCategory, Set<SourceID>)] = [
            (.cpu, [.cpuFast]), (.ram, [.memoryFast]), (.sensors, [.sensors]), (.battery, [.batteryCharge, .batteryHealth])]
        for (category, sources) in wanted {
            if let token = runtime.subscribe(category: category, sources: sources, receive: { [weak self] in self?.receive($0) }) {
                tokens.append(token)
            }
        }
        stopTimer = every(Self.interval) { [weak self] in self?.record() }
    }

    private func load() {
        struct Version: Decodable { let version: Int }
        let data: Data?
        do { data = try persistence.load() } catch { loadFailed = true; return }
        guard let data else { return }
        guard let saved = try? JSONDecoder().decode(Version.self, from: data) else { loadFailed = true; return }
        if saved.version > ReportsHistory.currentVersion {
            readOnly = true
            history = (try? JSONDecoder().decode(ReportsHistory.self, from: data)) ?? ReportsHistory()
            return
        }
        guard let decoded = try? JSONDecoder().decode(ReportsHistory.self, from: data) else { loadFailed = true; return }
        history = decoded.pruned(now: now())
    }

    func receive(_ frames: [MonitoringDelivery]) {
        guard started, !stopped, !readOnly, !loadFailed else { return }
        for frame in frames {
            if let last = counted[frame.source], last == (frame.generation, frame.acquisitionID) { continue }
            counted[frame.source] = (frame.generation, frame.acquisitionID)
            take(frame)
        }
    }

    private func take(_ frame: MonitoringDelivery) {
        func value(_ name: String) -> Double? {
            guard let sample = frame.samples.first(where: { $0.id.rawValue == name }),
                  case .available(let number) = sample.state else { return nil }
            return number.value
        }
        switch frame.source {
        case .cpuFast:
            if let cpu = value("cpu.usage") { pending.cpu.append(cpu) }
        case .memoryFast:
            if let used = value("memory.used"), let total = value("memory.total"), total > 0 {
                pending.memory.append(used / total * 100)
            }
        case .sensors:
            if let temperature = value("sensors.temperature") {
                pending.temperature = max(pending.temperature ?? temperature, temperature)
            }
        case .batteryCharge:
            for detail in frame.details {
                guard case .available(.batteryCharge(let battery)) = detail.state, battery.presence == .present else { continue }
                pending.charge = battery.chargePercent?.value ?? pending.charge
                pending.charging = battery.charging ?? pending.charging
                if let onCharger = battery.powerSource.map({ $0 == .adapter }) {
                    if lastOnCharger == false && onCharger { pending.plugIns += 1 }
                    lastOnCharger = onCharger
                    pending.onCharger = onCharger
                }
            }
        case .batteryHealth:
            // Merge each valid field independently. A missing/stale field cannot erase a
            // reading already accepted for today, including one loaded from v1 history.
            let today = calendar.startOfDay(for: now())
            for sample in frame.samples {
                guard case .available(let number) = sample.state,
                      sample.displayTime <= now(), calendar.startOfDay(for: sample.displayTime) == today else { continue }
                let capacity = sample.id.rawValue == "battery.health" ? BatteryCapacityEstimate.percent(number.value)?.value : nil
                let cycles = sample.id.rawValue == "battery.cycles" && (0...100000).contains(number.value)
                    ? Int(exactly: number.value) : nil
                guard capacity != nil || cycles != nil else { continue }
                if latestHealth?.day != today {
                    let saved = history.health.last { $0.day == today }
                    latestHealth = (today, saved?.capacity, saved?.cycles, nil, nil)
                }
                if let capacity, latestHealth?.capacityAt.map({ sample.displayTime >= $0 }) ?? true {
                    latestHealth?.capacity = capacity
                    latestHealth?.capacityAt = sample.displayTime
                }
                if let cycles, latestHealth?.cyclesAt.map({ sample.displayTime >= $0 }) ?? true {
                    latestHealth?.cycles = cycles
                    latestHealth?.cyclesAt = sample.displayTime
                }
            }
        default:
            break
        }
    }

    /// Saves one point from the readings since the last one, and today's battery health.
    func record() {
        guard started, !stopped, !readOnly else { return }
        let reading = pending
        pending = Pending()
        guard reading.hasReading else { return }
        let date = now()
        var next = history.pruned(now: date)
        next.points.append(ReportPoint(at: date, charge: reading.charge, charging: reading.charging, onCharger: reading.onCharger,
                                       cpu: Self.average(reading.cpu), memory: Self.average(reading.memory),
                                       temperature: reading.temperature,
                                       plugIns: reading.onCharger == nil && reading.plugIns == 0 ? nil : reading.plugIns,
                                       resumed: resumeNext ? true : nil))
        resumeNext = false
        if let health = latestHealth, health.day == calendar.startOfDay(for: date) {
            let today = ReportHealth(day: calendar.startOfDay(for: date), capacity: health.capacity, cycles: health.cycles)
            if let index = next.health.lastIndex(where: { $0.day == today.day }) { next.health[index] = today }
            else { next.health.append(today) }
        }
        history = next
        save()
        changed()
    }

    private static func average(_ values: [Double]) -> Double? {
        values.isEmpty ? nil : values.reduce(0, +) / Double(values.count)
    }

    private func save() {
        guard !readOnly, !loadFailed else { return }
        do {
            try persistence.save(try JSONEncoder().encode(history))
            saveFailed = false
        } catch {
            saveFailed = true
        }
    }

    /// Readings taken before the Mac slept don't count toward the next point.
    func wake() {
        pending = Pending()
        resumeNext = true
    }

    /// Removes every saved point and health reading; a history that couldn't be
    /// read is replaced, and recording starts.
    func clear() throws {
        guard !readOnly else { throw ReportsFailure.readOnly }
        let empty = ReportsHistory()
        do { try persistence.save(try JSONEncoder().encode(empty)) } catch { throw ReportsFailure.persistence }
        history = empty
        saveFailed = false
        if loadFailed {
            loadFailed = false
            if started && !stopped { begin() }
        }
        changed()
    }

    func shutdown() {
        guard !stopped else { return }
        stopped = true
        stopTimer?()
        stopTimer = nil
        for token in tokens { runtime.unsubscribe(token) }
        tokens.removeAll()
        observers.removeAll()
    }
}

import AppKit
import BatteryBarCore
import Darwin
import IOKit.pwr_mgt

/// One power assertion as macOS lists it (B6, Issue #456). The type, level, name
/// and reason are documented keys; the process name, the start time and the pid
/// it was made for are read only when macOS includes them.
struct AwakeAssertion: Equatable {
    let pid: Int32
    let type: String
    let level: Int
    let name: String
    var reason: String? = nil
    var processName: String? = nil
    var started: Date? = nil
    var onBehalfOf: Int32? = nil

    /// From `IOPMCopyAssertionsByProcess`: assertions by owning pid. One without a type is skipped.
    static func parse(_ byPID: [NSNumber: [[String: Any]]]) -> [AwakeAssertion] {
        byPID.flatMap { pid, list in
            list.compactMap { entry -> AwakeAssertion? in
                guard let type = entry[kIOPMAssertionTypeKey] as? String else { return nil }
                return AwakeAssertion(pid: pid.int32Value, type: type, level: (entry[kIOPMAssertionLevelKey] as? NSNumber)?.intValue ?? 0,
                                      name: entry[kIOPMAssertionNameKey] as? String ?? "",
                                      reason: entry[kIOPMAssertionHumanReadableReasonKey] as? String,
                                      processName: entry["Process Name"] as? String, started: entry["AssertStartWhen"] as? Date,
                                      onBehalfOf: (entry["AssertionOnBehalfOfPID"] as? NSNumber)?.int32Value)
            }
        }
    }
}

/// A process as far as Haris can tell without reading its files.
struct AwakeProcess: Equatable {
    let name: String
    /// The outermost app bundle it runs from; nil outside any app.
    var app: String? = nil
    /// An XPC service working for an app (WebKit's, say): that app shows through its own hold.
    var service = false
}

/// Everything the card reads, injected so tests never touch the Mac's real power state.
struct AwakeEnvironment {
    /// nil when macOS couldn't list them.
    var assertions: () -> [AwakeAssertion]?
    var process: (Int32) -> AwakeProcess?
    /// A running app's own icon, by its bundle path.
    var icon: (String) -> NSImage? = { _ in nil }
    var ownPID: Int32
    var now: () -> Date
    var every: (Double, @escaping () -> Void) -> () -> Void = { _, _ in {} }
    var inBackground: (@escaping () -> Void) -> Void = { $0() }
    var onMain: (@escaping () -> Void) -> Void = { $0() }

    static func live() -> AwakeEnvironment {
        func runningApp(_ path: String) -> NSRunningApplication? {
            NSWorkspace.shared.runningApplications.first { $0.bundleURL?.path == path }
        }
        return AwakeEnvironment(
            assertions: {
                var list: Unmanaged<CFDictionary>?
                guard IOPMCopyAssertionsByProcess(&list) == kIOReturnSuccess, let raw = list?.takeRetainedValue() as NSDictionary? else {
                    return nil
                }
                // Entry by entry, so one of an unexpected shape doesn't lose the rest.
                var byPID: [NSNumber: [[String: Any]]] = [:]
                for (key, value) in raw {
                    guard let pid = key as? NSNumber, let entries = value as? [Any] else { continue }
                    byPID[pid] = entries.compactMap { $0 as? [String: Any] }
                }
                return AwakeAssertion.parse(byPID)
            },
            process: { pid in
                var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
                let path = proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 ? String(cString: buffer) : nil
                let running = NSRunningApplication(processIdentifier: pid)
                let app = path.flatMap(AwakeKeepers.app(of:)) ?? running?.bundleURL.flatMap({ AwakeKeepers.app(of: $0.path) })
                if let app { return AwakeProcess(name: runningApp(app)?.localizedName ?? AwakeKeepers.appName(app), app: app) }
                guard let name = running?.localizedName ?? path.map({ ($0 as NSString).lastPathComponent }) else { return nil }
                return AwakeProcess(name: name, service: path?.contains(".xpc/") ?? false)
            },
            icon: { runningApp($0)?.icon },
            ownPID: ProcessInfo.processInfo.processIdentifier, now: { Date() },
            every: SmartPowerView.timer,
            inBackground: { work in queue.async(execute: work) },
            onMain: { work in DispatchQueue.main.async(execute: work) })
    }
    private static let queue = DispatchQueue(label: "Haris awake keepers", qos: .utility)
}

struct AwakeRow: Equatable {
    /// The app's bundle path, or "process:" and the process name.
    let id: String
    let name: String
    let detail: String
    let keepsScreenOn: Bool
}

/// Reads what keeps the Mac awake while the Smart Power page is shown, every few
/// seconds in the background. It only reads. Main thread only.
final class AwakeKeepers {
    static let interval: Double = 5
    /// Holds that stop idle sleep, and those that also keep the display on.
    static let sleepTypes: Set<String> = [kIOPMAssertPreventUserIdleSystemSleep as String, kIOPMAssertionTypeNoIdleSleep as String,
                                          kIOPMAssertionTypePreventSystemSleep as String]
    static let screenTypes: Set<String> = [kIOPMAssertPreventUserIdleDisplaySleep as String, kIOPMAssertionTypeNoDisplaySleep as String]

    private let environment: AwakeEnvironment
    /// nil until the first read comes back.
    private(set) var rows: [AwakeRow]?
    var onChange: () -> Void = {}
    private var stopTimer: (() -> Void)?
    private var reading = false
    /// Bumped by stop, so a read that comes back after it is dropped.
    private var generation: UInt64 = 0

    init(environment: AwakeEnvironment) { self.environment = environment }
    deinit { stopTimer?() }

    func start() {
        if stopTimer == nil { stopTimer = environment.every(Self.interval) { [weak self] in self?.read() } }
        read()
    }
    func stop() {
        stopTimer?(); stopTimer = nil
        generation &+= 1
        reading = false
    }
    func icon(_ id: String) -> NSImage? { id.hasPrefix("/") ? environment.icon(id) : nil }

    private func read() {
        guard !reading else { return }
        reading = true
        let turn = generation, environment = self.environment
        environment.inBackground { [weak self] in
            let assertions = environment.assertions()
            environment.onMain { [weak self] in
                guard let self, turn == self.generation else { return }
                self.reading = false
                // A failed read changes nothing: never a false "nothing keeps it awake".
                guard let assertions else { return }
                let next = Self.rows(assertions, process: environment.process, ownPID: environment.ownPID, now: environment.now())
                guard next != self.rows else { return }
                self.rows = next
                self.onChange()
            }
        }
    }

    /// One row per app (or process outside any app): screen-on first, then by name.
    static func rows(_ assertions: [AwakeAssertion], process: (Int32) -> AwakeProcess?, ownPID: Int32, now: Date) -> [AwakeRow] {
        struct Group { var name: String; var screen = false; var started: Date?; var reasons: [(Date?, String)] = [] }
        var groups: [String: Group] = [:]
        var known: [Int32: AwakeProcess?] = [:]
        func lookup(_ pid: Int32) -> AwakeProcess? {
            if let found = known[pid] { return found }
            let found = process(pid); known[pid] = found; return found
        }
        for assertion in assertions where assertion.level > 0 && (sleepTypes.contains(assertion.type) || screenTypes.contains(assertion.type)) {
            let holder = lookup(assertion.pid) ?? assertion.processName.map { AwakeProcess(name: $0) }
            // powerd's own hold only follows the display being on: the usual schedule.
            if holder?.name == "powerd", assertion.onBehalfOf == nil { continue }
            let owner: AwakeProcess
            if let pid = assertion.onBehalfOf {
                // Made for another process: it counts for that one (its app, if any). An XPC service is
                // dropped, since the app it works for shows through its own hold.
                guard let made = lookup(pid), !made.service else { continue }
                owner = made
            } else {
                guard let holder else { continue }
                owner = holder
            }
            let key = owner.app ?? "process:" + owner.name
            var group = groups[key] ?? Group(name: owner.name)
            group.screen = group.screen || screenTypes.contains(assertion.type)
            if let started = assertion.started { group.started = min(group.started ?? started, started) }
            let reason: String?
            if assertion.pid == ownPID { reason = "Smart Power" }
            else if holder?.name == "coreaudiod" { reason = "Playing audio" }
            else if (assertion.reason ?? assertion.name).localizedCaseInsensitiveContains("playback") { reason = "Playing media" }
            else { reason = readable(assertion.reason) ?? readable(assertion.name) }
            if let reason { group.reasons.append((assertion.started, reason)) }
            groups[key] = group
        }
        return groups.map { key, group in
            let reason = group.reasons.min { a, b in
                let x = a.0 ?? .distantFuture, y = b.0 ?? .distantFuture
                return x != y ? x < y : a.1 < b.1
            }?.1
            let parts = [reason, group.started.map { held(since: $0, now: now) }].compactMap { $0 }
            return AwakeRow(id: key, name: group.name, detail: parts.isEmpty ? "No reason given" : parts.joined(separator: " · "),
                            keepsScreenOn: group.screen)
        }.sorted { a, b in
            if a.keepsScreenOn != b.keepsScreenOn { return a.keepsScreenOn }
            let order = a.name.localizedCaseInsensitiveCompare(b.name)
            return order != .orderedSame ? order == .orderedAscending : a.id < b.id
        }
    }

    /// Words a person wrote: more than one word, short, and not an identifier or a system description.
    private static func readable(_ text: String?) -> String? {
        guard let text = text?.trimmingCharacters(in: .whitespacesAndNewlines), text.contains(" "), text.count <= 60,
              text.rangeOfCharacter(from: CharacterSet(charactersIn: "<>{}[]")) == nil,
              let first = text.split(separator: " ").first, first.filter({ $0 == "." }).count < 2 else { return nil }
        return text
    }

    /// "just now", "for 25 min", "for 1 h", "for 2 h 5 min".
    static func held(since started: Date, now: Date) -> String {
        let minutes = Int(now.timeIntervalSince(started) / 60)
        if minutes < 1 { return "just now" }
        let hours = minutes / 60, rest = minutes % 60
        if hours == 0 { return "for \(rest) min" }
        return rest == 0 ? "for \(hours) h" : "for \(hours) h \(rest) min"
    }

    /// The outermost app bundle in a path ("…/zoom.us.app/…/cpthost.app/…" is zoom.us.app); nil outside any.
    static func app(of path: String) -> String? { ProcessGrouping.appBundle(of: path) }
    static func appName(_ app: String) -> String { ProcessGrouping.bundleName(app) }
}

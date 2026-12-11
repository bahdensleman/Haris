import Foundation
import Darwin
struct OpenPortRecord: Equatable {
    let id: String
    let pid: Int32
    let uid: UInt32
    var name: String
    let port: UInt16
    let transport: String
    let scope: String
    var quitIdentity: QuitAppIdentity?
}
struct OpenPortsScan: Equatable {
    var records: [OpenPortRecord] = []
    var limited = false
    var unavailable = false
}
enum OpenPortsParser {
    static func arguments(uid: UInt32) -> [String] { ["-n", "-P", "-l", "-b", "-w", "-M", "-a", "-u\(uid)", "-i", "-F0pcuftPnT"] }
    static func parse(_ data: Data, uid: UInt32) -> OpenPortsScan {
        guard data.count <= 1024 * 1024 else { return .init(limited: true) }
        if data.isEmpty { return .init() }
        guard data.contains(0), let text = String(data: data, encoding: .utf8) else { return .init(limited: true) }
        var result = OpenPortsScan(), pid: Int32?, owner: UInt32?, command = "Process", fields: [Character: String] = [:]
        var processInvalid = false, fileInvalid = false, seen = Set<String>(), fieldCount = 0
        func flush() {
            defer { fields = [:]; fileInvalid = false }
            guard fields["f"] != nil else { return }
            guard !processInvalid, !fileInvalid, let pid, pid > 1, owner == uid,
                  let descriptor = fields["f"], Int(descriptor.prefix(while: \.isNumber)) != nil,
                  let transport = fields["P"], ["TCP", "UDP"].contains(transport), ["IPv4", "IPv6"].contains(fields["t"] ?? ""),
                  let endpoint = fields["n"] else { result.limited = true; return }
            if transport == "TCP" && fields["T"] != "ST=LISTEN" { return }
            // A connected UDP socket has a peer ("->"); only bound-only UDP sockets are open ports.
            if transport == "UDP" && endpoint.contains("->") { return }
            let local = endpoint.components(separatedBy: "->")[0]
            guard let colon = local.lastIndex(of: ":"), let port = UInt16(local[local.index(after: colon)...]), port > 0 else { result.limited = true; return }
            var host = String(local[..<colon]); if host.hasPrefix("["), host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
            if let zoneStart = host.firstIndex(of: "%") { host = String(host[..<zoneStart]) }
            let scope: String
            if ["*", "0.0.0.0", "::"].contains(host) { scope = "All interfaces" }
            else {
                var v4 = in_addr(), v6 = in6_addr()
                guard inet_pton(AF_INET, host, &v4) == 1 || inet_pton(AF_INET6, host, &v6) == 1 else { result.limited = true; return }
                let ipv6 = withUnsafeBytes(of: &v6) { Array($0) }
                let mappedLoopback = ipv6.prefix(10).allSatisfy { $0 == 0 } && ipv6[10] == 255 && ipv6[11] == 255 && ipv6[12] == 127
                let linkLocalLoopback = ipv6[0] == 0xfe && ipv6[1] == 0x80 && ipv6[4..<15].allSatisfy { $0 == 0 } && ipv6[15] == 1
                scope = host.hasPrefix("127.") || host == "::1" || mappedLoopback || linkLocalLoopback ? "This Mac only" : "Local interface"
            }
            let id = "\(pid)-\(descriptor)-\(transport)-\(port)-\(scope)"
            guard seen.insert(id).inserted else { return }
            guard result.records.count < 200 else { result.limited = true; return }
            let safe = command.contains("/") || command.contains("@") ? "Process" : String(Fmt.sanitized(command).filter { !$0.isNewline && !$0.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) }.prefix(128))
            result.records.append(.init(id: id, pid: pid, uid: uid, name: safe.isEmpty ? "Process" : safe, port: port, transport: transport, scope: scope))
        }
        for raw in text.split(separator: "\0", omittingEmptySubsequences: true) {
            fieldCount += 1; if fieldCount > 10000 { result.limited = true; break }
            let field = raw.drop(while: { $0 == "\n" })
            guard !field.isEmpty else { continue }
            guard field.utf8.count <= 8192, let tag = field.first else { result.limited = true; fileInvalid = true; continue }
            let value = String(field.dropFirst())
            switch tag {
            case "p": flush(); pid = Int32(value); owner = nil; command = "Process"; processInvalid = pid == nil
            case "u": if owner != nil || fields["f"] != nil { processInvalid = true }; owner = UInt32(value)
            case "c": command = value
            case "f": flush(); fields["f"] = value
            case "t", "P", "n": if fields[tag] != nil { fileInvalid = true }; fields[tag] = value
            case "T": if value.hasPrefix("ST=") { if fields["T"] != nil { fileInvalid = true }; fields["T"] = value }
            default: break
            }
        }
        flush(); return result
    }
}
struct OpenPortsEnvironment {
    var uid: UInt32
    var now: () -> Double
    /// Complete exactly once after owned resources are closed/reaped, including cancellation.
    var scan: (@escaping (OpenPortsScan) -> Void) -> () -> Void
    var watchSleep: (@escaping () -> Void) -> () -> Void
}
final class OpenPortsController {
    var onChange: () -> Void = {}
    private(set) var scanning = false
    private(set) var result: OpenPortsScan?
    private(set) var checkedAt: Date?
    private(set) var message = "Choose Refresh Ports."
    private(set) var confirmation: QuitAppsConfirmation?
    private let environment: OpenPortsEnvironment
    private let quitApps: QuitAppsController
    private var attached = false, ownsQuit = false, token = UUID(), watchToken = UUID()
    private var stopWork: (() -> Void)?, stopWatch: (() -> Void)?, sampledAt: Double?
    private var pendingRow: OpenPortRecord?
    // Cancellation requests a stop; only the scan completion proves its child was reaped.
    private var activeRead: UUID?
    private var idleWaiters: [() -> Void] = []
    var isIdle: Bool { activeRead == nil }
    init(environment: OpenPortsEnvironment, quitApps: QuitAppsController) { self.environment = environment; self.quitApps = quitApps }
    deinit { stopWork?(); stopWatch?(); if ownsQuit { quitApps.detach() } }
    func attach() {
        guard !attached else { return }; attached = true; watchToken = UUID(); let id = watchToken
        let stop = environment.watchSleep { [weak self] in guard let self, attached, watchToken == id else { return }; cancel() }
        if attached && watchToken == id { stopWatch = stop } else { stop() }; onChange()
    }
    func detach() {
        attached = false; watchToken = UUID(); let stop = stopWatch; stopWatch = nil; stop?(); cancel()
        if ownsQuit { quitApps.detach(); ownsQuit = false }
    }
    func whenIdle(_ completion: @escaping () -> Void) {
        if isIdle { completion() } else { idleWaiters.append(completion) }
    }
    func refresh() {
        guard attached, !scanning, isIdle else { return }; cancel(); scanning = true; message = "Reading your local ports…"; let id = token; activeRead = id
        let stop = environment.scan { [weak self] result in
            guard let self, activeRead == id else { return }
            activeRead = nil
            defer {
                if isIdle { let waiters = idleWaiters; idleWaiters = []; waiters.forEach { $0() } }
            }
            guard attached, scanning, token == id else {
                if attached { message = "Choose Refresh Ports. No network probe is sent."; onChange() }
                return
            }
            scanning = false; stopWork = nil; self.result = result; sampledAt = environment.now(); checkedAt = Date()
            if result.unavailable { message = "Ports unavailable. No complete snapshot was read." }
            else if result.limited { message = "Limited snapshot: some records could not be read or verified. Refresh before acting." }
            else { message = result.records.isEmpty ? "No matching ports found in this snapshot. Visibility can be limited." : "Snapshot only. Open does not mean unsafe. Refresh before quitting if more than 30 seconds old." }
            onChange()
        }
        if scanning && token == id { stopWork = stop } else { stop() }; onChange()
    }
    func cancel() {
        token = UUID(); scanning = false; let stop = stopWork; stopWork = nil; result = nil; sampledAt = nil; checkedAt = nil; cancelQuit()
        message = isIdle ? "Choose Refresh Ports. No network probe is sent." : "Stopping the local reader…"; stop?(); onChange()
    }
    func canQuit(_ row: OpenPortRecord) -> Bool {
        guard attached, !scanning, result?.unavailable == false, result?.records.contains(row) == true,
              let time = sampledAt, environment.now().isFinite, environment.now() >= time, environment.now() - time <= 30,
              row.uid == environment.uid, let identity = row.quitIdentity, identity.uid == environment.uid, identity.pid == row.pid else { return false }
        return true
    }
    func reviewQuit(_ row: OpenPortRecord) {
        cancelQuit()
        guard canQuit(row), let identity = row.quitIdentity else { message = "Refresh Ports first, or quit this process in its own app or terminal."; onChange(); return }
        quitApps.attach(); ownsQuit = true; quitApps.refresh(); quitApps.select(identity, true); quitApps.review()
        guard let review = quitApps.confirmation, review.apps.count == 1, review.apps[0].identity == identity else { message = "This app is protected, kept open, or has changed. Refresh before trying again."; onChange(); return }
        confirmation = review; pendingRow = row; onChange()
    }
    func cancelQuit() { confirmation = nil; pendingRow = nil; if ownsQuit { quitApps.cancelConfirmation() }; onChange() }
    func confirmQuit(_ id: UUID) {
        guard confirmation?.id == id else { return }
        guard quitApps.confirmation?.id == id, let row = pendingRow, canQuit(row), let identity = row.quitIdentity else { cancelQuit(); message = "The app changed, nothing was quit. Refresh Ports before trying again."; onChange(); return }
        confirmation = nil; pendingRow = nil; quitApps.confirm(id)
        if quitApps.results[identity] == .changed || quitApps.results[identity] == .notListed || quitApps.results[identity] == nil {
            message = "The app changed, nothing was quit. Refresh Ports before trying again."; onChange(); return
        }
        let outcome = quitApps.results[identity]?.rawValue ?? "App changed — refresh"
        message = "\(outcome). Refresh Ports to see a new snapshot. Nothing is force-quit."; onChange()
    }
}

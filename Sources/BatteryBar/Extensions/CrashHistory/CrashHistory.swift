import Foundation
import CryptoKit

enum CrashReportKind: String { case app = "App crash", restart = "System panic report" }
struct CrashReport: Equatable { let id: String; let name: String; let date: Date; let kind: CrashReportKind }
struct CrashHistoryScan: Equatable {
    var reports: [CrashReport] = []
    var readableLocations = 0
    var unavailableLocations = 0
    var skipped = 0
    var limited = false
}
enum CrashReportClassification { case report(CrashReport), ignored, malformed }
enum CrashReportParser {
    static func ignoredName(_ name: String) -> Bool {
        let name = name.lowercased(); return name.hasPrefix("jetsamevent") || name.hasPrefix("stackshot")
    }
    static func classify(_ data: Data, extension ext: String, now: Date) -> CrashReportClassification {
        if let line = data.split(separator: 10, omittingEmptySubsequences: false).first,
           let header = (try? JSONSerialization.jsonObject(with: Data(line))) as? [String: Any],
           let bug = (header["bug_type"] as? String) ?? (header["bug_type"] as? NSNumber)?.stringValue,
           !["309", "210"].contains(bug) { return .ignored }
        guard let report = parse(data, extension: ext, now: now, enforceRetention: false) else { return .malformed }
        return report.date < now.addingTimeInterval(-30 * 86400) ? .ignored : .report(report)
    }
    static func parse(_ data: Data, extension ext: String, now: Date, enforceRetention: Bool = true) -> CrashReport? {
        guard !data.isEmpty, data.count <= 16 * 1024, ["ips", "crash", "panic"].contains(ext), let text = String(data: data, encoding: .utf8) else { return nil }
        var name: String?, date: Date?, incident: String?, kind = CrashReportKind.app
        if let headerData = text.components(separatedBy: "\n").first?.data(using: .utf8),
           let header = (try? JSONSerialization.jsonObject(with: headerData)) as? [String: Any] {
            let bug = (header["bug_type"] as? String) ?? (header["bug_type"] as? NSNumber)?.stringValue
            switch bug {
            case "309": name = header["app_name"] as? String
            case "210": kind = .restart; name = "Mac restart report"
            default: return nil
            }
            date = timestamp(header["timestamp"] as? String ?? ""); incident = header["incident_id"] as? String
        } else {
            let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
            func value(_ prefix: String) -> String? { lines.first(where: { $0.hasPrefix(prefix) }).map { String($0.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces) } }
            if ext == "panic" {
                guard lines.contains(where: { $0.hasPrefix("panic(cpu ") }) else { return nil }
                kind = .restart; name = "Mac restart report"
            } else {
                guard ext == "crash", value("Process:") != nil, value("Exception Type:") != nil else { return nil }
                name = value("Process:").map { $0.components(separatedBy: " [")[0] }
            }
            date = timestamp(value("Date/Time:") ?? ""); incident = value("Incident Identifier:")
        }
        guard let date, now.timeIntervalSince1970.isFinite, date <= now.addingTimeInterval(60), (!enforceRetention || date >= now.addingTimeInterval(-30 * 86400)) else { return nil }
        let id = incident.flatMap(UUID.init(uuidString:))?.uuidString ?? SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let raw = name ?? "App"
        let safe = raw.contains("/") || raw.contains("@") ? "App" : String(Fmt.sanitized(raw).filter { !$0.isNewline && !$0.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) }.prefix(128))
        return .init(id: id, name: safe.isEmpty ? "App" : safe, date: date, kind: kind)
    }
    private static func timestamp(_ value: String) -> Date? {
        guard value.utf8.count <= 80 else { return nil }
        let iso = ISO8601DateFormatter(); iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = iso.date(from: value) { return date }
        iso.formatOptions = [.withInternetDateTime]; if let date = iso.date(from: value) { return date }
        let formatter = DateFormatter(); formatter.locale = Locale(identifier: "en_US_POSIX"); formatter.isLenient = false; formatter.timeZone = TimeZone(secondsFromGMT: 0)
        for format in ["yyyy-MM-dd HH:mm:ss.SSSS Z", "yyyy-MM-dd HH:mm:ss.SSS Z", "yyyy-MM-dd HH:mm:ss.SS Z", "yyyy-MM-dd HH:mm:ss Z", "yyyy-MM-dd HH:mm:ss.SSSS", "yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd'T'HH:mm:ss.SSSS", "yyyy-MM-dd'T'HH:mm:ss"] { formatter.dateFormat = format; if let date = formatter.date(from: value) { return date } }
        return nil
    }
}
struct CrashHistoryEnvironment {
    var scan: (@escaping (CrashHistoryScan) -> Void) -> (() -> Void)
    var watchSleep: (@escaping () -> Void) -> (() -> Void)
}
/// Main-thread page owner; worker results are tokened and never survive detachment.
final class CrashHistoryController {
    var onChange: () -> Void = {}
    private(set) var scanning = false
    private(set) var result: CrashHistoryScan?
    private(set) var message = "Choose Scan Reports."
    private let environment: CrashHistoryEnvironment
    private var attached = false, token = UUID(), watchToken = UUID()
    private var stopWork: (() -> Void)?, stopWatch: (() -> Void)?
    init(environment: CrashHistoryEnvironment) { self.environment = environment }
    deinit { stopWork?(); stopWatch?() }
    func attach() {
        guard !attached else { return }; attached = true; watchToken = UUID(); let id = watchToken
        let stop = environment.watchSleep { [weak self] in guard let self, attached, watchToken == id, scanning else { return }; cancel(); message = "Scan stopped for sleep. No reports were saved."; onChange() }
        if attached && watchToken == id { stopWatch = stop } else { stop() }
        if !scanning && result == nil { message = "Choose Scan Reports. Reads available reports only; access is never changed automatically." }
        onChange()
    }
    func detach() { attached = false; watchToken = UUID(); let stop = stopWatch; stopWatch = nil; stop?(); cancel(); result = nil }
    func scan() {
        guard attached, !scanning else { return }
        cancel(); result = nil; scanning = true; message = "Reading available reports…"; let id = token; onChange()
        let stop = environment.scan { [weak self] result in
            guard let self, attached, scanning, token == id else { return }
            scanning = false; stopWork = nil; self.result = result
            if result.readableLocations == 0 { message = "Reports unavailable. macOS may restrict access; no crash count is known." }
            else if result.limited || result.unavailableLocations > 0 || result.skipped > 0 {
                message = "Limited view: some reports were unavailable, unsupported or outside scan limits. This is not a complete restart history."
            } else { message = result.reports.isEmpty ? "No reports available in this scan for the last 30 days. This does not mean the Mac never crashed." : "Available reports from the last 30 days. Reports are not a complete restart history." }
            onChange()
        }
        if scanning && token == id { stopWork = stop } else { stop() }
    }
    func cancel() { token = UUID(); scanning = false; let stop = stopWork; stopWork = nil; stop?(); message = "Scan stopped. No sent data or saved reports."; onChange() }
}

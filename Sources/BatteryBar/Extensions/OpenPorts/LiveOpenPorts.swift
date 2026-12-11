import AppKit
import Darwin
extension OpenPortsEnvironment {
    static func live() -> Self {
        let worker = DispatchQueue(label: "Haris.own-port-reader", qos: .utility)
        let uid = getuid()
        return .init(uid: uid, now: { ProcessInfo.processInfo.systemUptime }, scan: { complete in
            // Capture GUI identity before the command. Apps that appear or change during it get no Quit action.
            let before = Dictionary(NSWorkspace.shared.runningApplications.prefix(512).compactMap(QuitAppsNative.snapshot).map { ($0.identity.pid, $0) }, uniquingKeysWith: { first, _ in first })
            let cancellation = ToolCancellation()
            worker.async {
                let command = PortCommand.live(uid: uid, cancelled: { cancellation.isCancelled })
                var result = command.data.map { OpenPortsParser.parse($0, uid: uid) } ?? .init(unavailable: true)
                result.limited = result.limited || command.limited
                let parsed = result
                DispatchQueue.main.async {
                    // PortCommand has closed and reaped its child even when cancelled.
                    guard !cancellation.isCancelled else { complete(.init(unavailable: true)); return }
                    var validated = OpenPortsBinding.bind(parsed.records, uid: uid, before: before,
                        current: { pid in NSRunningApplication(processIdentifier: pid).flatMap(QuitAppsNative.snapshot) }, owns: { pid in
                            var info = proc_bsdinfo()
                            return proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, Int32(MemoryLayout<proc_bsdinfo>.size)) == MemoryLayout<proc_bsdinfo>.size &&
                                info.pbi_pid == UInt32(pid) && info.pbi_uid == uid && info.pbi_ruid == uid && info.pbi_svuid == uid
                        })
                    validated.limited = validated.limited || parsed.limited; validated.unavailable = parsed.unavailable
                    complete(validated)
                }
            }
            return { cancellation.cancel() }
        }, watchSleep: { callback in
            let center = NSWorkspace.shared.notificationCenter
            let token = center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { _ in callback() }
            return { center.removeObserver(token) }
        })
    }
}

enum OpenPortsBinding {
    static func bind(_ rows: [OpenPortRecord], uid: UInt32, before: [Int32: QuitApp], current: (Int32) -> QuitApp?, owns: (Int32) -> Bool) -> OpenPortsScan {
        var result = OpenPortsScan(limited: rows.count > 200)
        for row in rows.prefix(200) {
            guard row.pid > 1, row.uid == uid, owns(row.pid) else { result.limited = true; continue }
            var mapped = row; mapped.quitIdentity = nil
            if let earlier = before[row.pid], let app = current(row.pid), app.regular, !app.protected,
               app.identity == earlier.identity, app.identity.uid == uid, app.identity.pid == row.pid {
                mapped.name = app.name; mapped.quitIdentity = app.identity
            }
            result.records.append(mapped)
        }
        return result
    }
}

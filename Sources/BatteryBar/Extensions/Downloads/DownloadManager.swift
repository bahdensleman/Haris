import Foundation
import BatteryBarCore
import BatteryBarPlatform

/// One request in flight; nothing is reported after `cancel()`.
protocol DownloadConnection: AnyObject { func cancel() }

/// What a request reports, on the main thread.
enum DownloadEvent: Equatable {
    /// The server answered. After `.restart` or `.refused` nothing more comes.
    case answered(DownloadAnswer, name: String?, validator: String?)
    /// Bytes now in the part.
    case progress(Int64)
    case finished
    /// Stopped by the network or the disk, with the reason the owner sees.
    case failed(String)
}

/// The network side: fetches a link into Haris's unfinished part.
protocol DownloadTransport {
    /// Asks for `url` from byte `from` (only while `validator` still matches) and
    /// writes it into `part`: emptied for `.fresh`, continued for `.continues`.
    func fetch(_ url: URL, into part: URL, from: Int64, validator: String?,
               events: @escaping (DownloadEvent) -> Void) -> DownloadConnection
}

/// The file side: Haris's own unfinished parts and the Downloads folder.
protocol DownloadFiles {
    /// The unfinished part of a download, in Haris's own folder.
    func part(for id: String) -> URL
    /// Removes Haris's own unfinished part, and nothing else.
    func removePart(for id: String)
    /// Moves the finished part into the Downloads folder under a free name, marked as
    /// downloaded from `source`; returns where it went.
    func deliver(part id: String, name: String, source: URL) throws -> String
    /// Shows a finished file in Finder.
    func reveal(_ path: String)
}

struct DownloadsEnvironment {
    var transport: DownloadTransport
    var files: DownloadFiles
    /// The list, saved in Haris's own folder.
    var persistence: DiskBreakdownPersistence
    var notifications: NotificationService
    var now: () -> Date = Date.init
    var newID: () -> String = { UUID().uuidString }
}

/// The app's downloads. Lives with the app, so downloads go on with
/// the window closed. Confined to the main thread.
final class DownloadManager {
    enum Added: Equatable { case started, notALink }
    private(set) var items: [Download] = []
    private let environment: DownloadsEnvironment
    /// The request each running download waits on; events from any other are ignored.
    private var requests: [String: (connection: DownloadConnection, number: UInt64)] = [:]
    private var requestNumber: UInt64 = 0
    /// Bytes received over the last few seconds, for the speed.
    private var samples: [String: [(time: Date, bytes: Int64)]] = [:]
    private var lastSave = Date.distantPast
    private var observers: [UInt64: () -> Void] = [:]
    private var nextObserver: UInt64 = 0
    private static let speedWindow: TimeInterval = 3
    static let unusableAnswer = "The server's answer couldn't be used"
    /// A video site or any other page: the tool downloads files only.
    static let webPageReason = "This link opens a web page, not a file"
    /// Progress is saved at most this often; every other change at once.
    private static let progressSaveInterval: TimeInterval = 5

    init(environment: DownloadsEnvironment) {
        self.environment = environment
    }

    /// Reads the saved list; a download that was running comes back paused.
    func load() {
        guard let data = try? environment.persistence.load(),
              let saved = try? JSONDecoder().decode([Download].self, from: data) else { return }
        items = saved.map { download in
            var download = download
            if download.state == .running { download.state = .paused }
            return download
        }
    }
    func observe(_ changed: @escaping () -> Void) -> UInt64 {
        nextObserver &+= 1
        observers[nextObserver] = changed
        return nextObserver
    }
    func removeObserver(_ id: UInt64) { observers[id] = nil }

    func add(_ text: String) -> Added {
        guard let url = DownloadLink.parse(text) else { return .notALink }
        let download = Download(id: environment.newID(), url: url, name: DownloadName.safe(nil, url: url))
        items.append(download)
        askForNotificationsOnce()
        request(download.id, from: 0, validator: nil)
        save()
        changed()
        return .started
    }

    func pause(_ id: String) {
        guard let index = index(id), items[index].state == .running else { return }
        stopRequest(id)
        items[index].state = .paused
        save()
        changed()
    }

    /// Continues a paused or stopped download; false when there is nothing to continue.
    @discardableResult func resume(_ id: String) -> Bool {
        guard let index = index(id), requests[id] == nil else { return false }
        switch items[index].state {
        case .paused, .failed: break
        case .running, .done: return false
        }
        items[index].state = .running
        // Continued only when the server can prove it is the same file; otherwise from the start.
        if items[index].received > 0, items[index].validator == nil {
            items[index].received = 0
            items[index].startedOver = true
        }
        request(id, from: items[index].received, validator: items[index].validator)
        save()
        changed()
        return true
    }

    /// Takes a download off the list. An unfinished part goes; a finished file stays.
    func remove(_ id: String) {
        guard let index = index(id) else { return }
        stopRequest(id)
        if items[index].state != .done { environment.files.removePart(for: id) }
        items.remove(at: index)
        save()
        changed()
    }

    func reveal(_ id: String) {
        guard let download = index(id).map({ items[$0] }), download.state == .done, let path = download.savedPath else { return }
        environment.files.reveal(path)
    }

    /// Bytes per second over the last few seconds, while running.
    func speed(_ id: String) -> Double? {
        guard requests[id] != nil, let samples = samples[id], let first = samples.first, let last = samples.last else { return nil }
        let seconds = last.time.timeIntervalSince(first.time)
        guard seconds >= 0.5 else { return nil }
        return Double(max(0, last.bytes - first.bytes)) / seconds
    }

    /// Quitting: running downloads pause and the list is saved.
    func shutdown() { pauseAll() }

    private func pauseAll() {
        for index in items.indices where items[index].state == .running {
            stopRequest(items[index].id)
            items[index].state = .paused
        }
        save()
    }

    // MARK: - Requests

    private func index(_ id: String) -> Int? { items.firstIndex { $0.id == id } }

    private func request(_ id: String, from: Int64, validator: String?) {
        guard let download = index(id).map({ items[$0] }) else { return }
        requestNumber &+= 1
        let number = requestNumber
        samples[id] = []
        let connection = environment.transport.fetch(download.url, into: environment.files.part(for: id),
                                                     from: from, validator: validator) { [weak self] event in
            guard let self, self.requests[id]?.number == number else { return }
            self.handle(event, id: id, from: from)
        }
        requests[id] = (connection, number)
    }

    private func stopRequest(_ id: String) {
        requests.removeValue(forKey: id)?.connection.cancel()
        samples[id] = nil
    }

    private func handle(_ event: DownloadEvent, id: String, from: Int64) {
        guard let index = index(id) else { return }
        switch event {
        case .answered(.fresh(let total), let name, let validator):
            // From the first byte: a resume the server couldn't continue started over.
            if from > 0 { items[index].startedOver = true }
            items[index].received = 0
            items[index].total = total
            items[index].validator = validator
            if let name { items[index].name = DownloadName.safe(name, url: items[index].url) }
            sample(id, 0)
            save()
        case .answered(.continues(let total), _, _):
            items[index].received = from
            if let total { items[index].total = total }
            sample(id, from)
            save()
        case .answered(.restart, _, _) where from == 0:
            // Already asked from the start: asking again would never end.
            requests[id] = nil
            stop(index, Self.unusableAnswer)
        case .answered(.restart, _, _):
            requests[id] = nil
            items[index].startedOver = true
            items[index].received = 0
            items[index].validator = nil
            request(id, from: 0, validator: nil)
            save()
        case .answered(.webPage, _, _):
            requests[id] = nil
            stop(index, Self.webPageReason)
        case .answered(.refused(let status), _, _):
            requests[id] = nil
            stop(index, DownloadFormat.refusal(status))
        case .progress(let bytes):
            items[index].received = bytes
            sample(id, bytes)
            if environment.now().timeIntervalSince(lastSave) >= Self.progressSaveInterval { save() }
        case .finished:
            stopRequest(id)
            finish(index)
        case .failed(let reason):
            requests[id] = nil
            stop(index, reason)
        }
        changed()
    }

    private func finish(_ index: Int) {
        let download = items[index]
        if let total = download.total, download.received < total {
            return stop(index, "The connection ended before the whole file arrived")
        }
        do {
            items[index].savedPath = try environment.files.deliver(part: download.id, name: download.name, source: download.url)
            items[index].state = .done
            items[index].startedOver = false
            save()
            notify(download.id, title: "Download finished", body: download.name)
        } catch {
            stop(index, "Couldn't save it to your Downloads folder")
        }
    }

    /// Stopped on its own: the part stays for a retry, and the owner is told why.
    private func stop(_ index: Int, _ reason: String) {
        samples[items[index].id] = nil
        items[index].state = .failed(reason)
        save()
        notify(items[index].id, title: "Download stopped", body: "\(items[index].name): \(reason)")
    }

    private func sample(_ id: String, _ bytes: Int64) {
        let now = environment.now()
        var list = samples[id] ?? []
        list.append((now, bytes))
        while list.count > 2, let first = list.first, now.timeIntervalSince(first.time) > Self.speedWindow { list.removeFirst() }
        samples[id] = list
    }

    // MARK: - Saving and telling

    private func save() {
        lastSave = environment.now()
        guard let data = try? JSONEncoder().encode(items) else { return }
        do { try environment.persistence.save(data) } catch {
            NSLog("Haris: couldn't save the downloads list: %@", String(describing: error))
        }
    }

    private func changed() { for observer in observers.values { observer() } }

    /// The first download asks macOS once, if notifications were never asked for.
    private func askForNotificationsOnce() {
        let notifications = environment.notifications
        notifications.permission { status in
            guard status == .notDetermined else { return }
            notifications.requestPermission { _ in }
        }
    }

    private func notify(_ id: String, title: String, body: String) {
        environment.notifications.post(identifier: "download.\(id)", title: title, body: body) { _ in }
    }
}

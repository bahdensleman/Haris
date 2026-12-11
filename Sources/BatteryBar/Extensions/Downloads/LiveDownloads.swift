import AppKit
import CoreServices
import BatteryBarPlatform

/// The live network side: URLSession, writing straight into the part on its own
/// queue, so the window never waits for the disk. Events go to the main thread.
final class URLSessionDownloadTransport: NSObject, DownloadTransport, URLSessionDataDelegate {
    /// One request. `cancel()` and the reports run on the main thread; the
    /// file and counters belong to the session's queue.
    final class Connection: DownloadConnection {
        let part: URL
        let from: Int64
        private let events: (DownloadEvent) -> Void
        private let queue: OperationQueue
        fileprivate var task: URLSessionTask?
        fileprivate var handle: FileHandle?
        fileprivate var written: Int64 = 0
        fileprivate var lastReport = Date.distantPast
        /// Ended by its own answer or a failure: the rest is not reported.
        fileprivate var ended = false
        private var cancelled = false

        init(part: URL, from: Int64, queue: OperationQueue, events: @escaping (DownloadEvent) -> Void) {
            self.part = part; self.from = from; self.queue = queue; self.events = events
        }
        /// Returns only once the part is closed: the caller may then remove it, or a
        /// new request may use it, without this one writing into it again.
        func cancel() {
            cancelled = true
            task?.cancel()
            let close = BlockOperation { [self] in
                ended = true
                self.close()
            }
            queue.addOperations([close], waitUntilFinished: true)
        }
        fileprivate func report(_ event: DownloadEvent) {
            DispatchQueue.main.async { [self] in
                guard !cancelled else { return }
                events(event)
            }
        }
        /// Keeps the part's first `offset` bytes and writes after them.
        fileprivate func open(keeping offset: Int64) throws {
            let files = FileManager.default
            try files.createDirectory(at: part.deletingLastPathComponent(), withIntermediateDirectories: true)
            if !files.fileExists(atPath: part.path), !files.createFile(atPath: part.path, contents: nil) {
                throw CocoaError(.fileWriteUnknown)
            }
            let handle = try FileHandle(forWritingTo: part)
            try handle.truncate(atOffset: UInt64(offset))
            try handle.seekToEnd()
            self.handle = handle
            written = offset
        }
        fileprivate func close() {
            try? handle?.close()
            handle = nil
        }
        /// The part's size on disk now.
        fileprivate var partSize: Int64 {
            ((try? FileManager.default.attributesOfItem(atPath: part.path))?[.size] as? NSNumber)?.int64Value ?? 0
        }
    }

    private let queue = OperationQueue()
    private var session: URLSession!
    /// Requests by task; touched only on `queue`.
    private var connections: [Int: Connection] = [:]
    private static let reportInterval: TimeInterval = 0.25

    init(configuration: URLSessionConfiguration = .default) {
        super.init()
        queue.maxConcurrentOperationCount = 1
        queue.qualityOfService = .utility
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCache = nil
        session = URLSession(configuration: configuration, delegate: self, delegateQueue: queue)
    }

    func fetch(_ url: URL, into part: URL, from: Int64, validator: String?,
               events: @escaping (DownloadEvent) -> Void) -> DownloadConnection {
        var request = URLRequest(url: url)
        // Byte offsets count the file as stored; a compressed transfer would count differently.
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if from > 0 {
            request.setValue("bytes=\(from)-", forHTTPHeaderField: "Range")
            if let validator { request.setValue(validator, forHTTPHeaderField: "If-Range") }
        }
        let task = session.dataTask(with: request)
        let connection = Connection(part: part, from: from, queue: queue, events: events)
        connection.task = task
        queue.addOperation { [self] in
            connections[task.taskIdentifier] = connection
            task.resume()
        }
        return connection
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let connection = connections[dataTask.taskIdentifier], !connection.ended else { return completionHandler(.cancel) }
        let http = response as? HTTPURLResponse
        let length = response.expectedContentLength >= 0 ? response.expectedContentLength : nil
        var answer = DownloadAnswer.read(status: http?.statusCode ?? 0, contentRange: http?.value(forHTTPHeaderField: "Content-Range"),
                                         contentLength: length, from: connection.from)
        // A part shorter than where it stopped can't be continued: padding it would spoil the file.
        if case .continues = answer, connection.partSize < connection.from { answer = .restart }
        // A compressed answer arrives decoded, so its bytes can't be counted for a resume.
        let encoding = http?.value(forHTTPHeaderField: "Content-Encoding")?.trimmingCharacters(in: .whitespaces).lowercased() ?? ""
        let encoded = !encoding.isEmpty && encoding != "identity"
        if encoded, case .continues = answer { answer = .restart }
        // Content-Length counts the compressed bytes, not the file: its size is unknown.
        if encoded, case .fresh = answer { answer = .fresh(total: nil) }
        // A web page (a video site's link, for one) is not a file: nothing is written.
        let type = http?.value(forHTTPHeaderField: "Content-Type")?.lowercased() ?? ""
        if type.hasPrefix("text/html") || type.hasPrefix("application/xhtml+xml") {
            switch answer {
            case .fresh, .continues: answer = .webPage
            case .restart, .refused, .webPage: break
            }
        }
        let name = http?.value(forHTTPHeaderField: "Content-Disposition") != nil ? response.suggestedFilename : response.url?.lastPathComponent
        let validator = encoded ? nil : DownloadValidator.pick(etag: http?.value(forHTTPHeaderField: "ETag"),
                                                               lastModified: http?.value(forHTTPHeaderField: "Last-Modified"),
                                                               date: http?.value(forHTTPHeaderField: "Date"))
        switch answer {
        case .fresh, .continues:
            do {
                if case .continues = answer { try connection.open(keeping: connection.from) } else { try connection.open(keeping: 0) }
            } catch {
                connection.ended = true
                connection.report(.failed(Self.diskReason))
                return completionHandler(.cancel)
            }
            connection.report(.answered(answer, name: name, validator: validator))
            completionHandler(.allow)
        case .restart, .refused, .webPage:
            connection.ended = true
            connection.report(.answered(answer, name: name, validator: validator))
            completionHandler(.cancel)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard let connection = connections[dataTask.taskIdentifier], !connection.ended, let handle = connection.handle else { return }
        do {
            try handle.write(contentsOf: data)
        } catch {
            connection.ended = true
            connection.close()
            connection.report(.progress(connection.written))
            connection.report(.failed(Self.diskReason))
            return dataTask.cancel()
        }
        connection.written += Int64(data.count)
        let now = Date()
        if now.timeIntervalSince(connection.lastReport) >= Self.reportInterval {
            connection.lastReport = now
            connection.report(.progress(connection.written))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let connection = connections.removeValue(forKey: task.taskIdentifier) else { return }
        let opened = connection.handle != nil
        connection.close()
        guard !connection.ended else { return }
        if (error as? URLError)?.code == .cancelled { return }
        // Bytes are reported only once the server's answer opened the part.
        if opened { connection.report(.progress(connection.written)) }
        connection.report(error.map { .failed(Self.reason($0)) } ?? .finished)
    }

    static let diskReason = "The file couldn't be written; your disk may be full"

    /// What the owner reads when the network stops a download.
    static func reason(_ error: Error) -> String {
        switch (error as? URLError)?.code {
        case .timedOut?: return "The server stopped answering"
        case .notConnectedToInternet?: return "Your Mac is offline"
        case .networkConnectionLost?: return "The connection dropped"
        case .cannotFindHost?, .dnsLookupFailed?: return "The server couldn't be found"
        case .secureConnectionFailed?, .serverCertificateUntrusted?, .serverCertificateHasBadDate?,
             .serverCertificateNotYetValid?, .serverCertificateHasUnknownRoot?:
            return "The server's secure connection couldn't be checked"
        default: return "The download couldn't continue"
        }
    }
}

/// The live file side: parts in Haris's own folder, finished files in Downloads.
struct LiveDownloadFiles: DownloadFiles {
    /// Haris's own folder for unfinished parts.
    let parts: URL
    /// Where finished files go.
    let downloads: URL
    /// Marks a file as downloaded from a link; tests can make it fail.
    var mark: (URL, URL) throws -> Void = LiveDownloadFiles.quarantine

    static var live: LiveDownloadFiles {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
        return LiveDownloadFiles(parts: support.appendingPathComponent("Haris/Downloads", isDirectory: true), downloads: downloads)
    }

    func part(for id: String) -> URL { parts.appendingPathComponent("\(id).part") }

    /// Only a `.part` file directly inside Haris's own folder is ever removed.
    func removePart(for id: String) {
        let url = part(for: id).standardizedFileURL
        guard url.deletingLastPathComponent().path == parts.standardizedFileURL.path, url.pathExtension == "part" else { return }
        try? FileManager.default.removeItem(at: url)
    }

    func deliver(part id: String, name: String, source: URL) throws -> String {
        let files = FileManager.default
        try files.createDirectory(at: downloads, withIntermediateDirectories: true)
        // Marked while still Haris's own part, so no file reaches Downloads unmarked.
        try mark(part(for: id), source)
        let free = DownloadName.free(name) { files.fileExists(atPath: downloads.appendingPathComponent($0).path) }
        let target = downloads.appendingPathComponent(free)
        // A move never replaces a file: it fails if one appeared there meanwhile.
        try files.moveItem(at: part(for: id), to: target)
        return target.path
    }

    /// The quarantine mark macOS checks before a downloaded file first opens.
    static func quarantine(_ file: URL, source: URL) throws {
        var file = file
        var values = URLResourceValues()
        values.quarantineProperties = [kLSQuarantineTypeKey as String: kLSQuarantineTypeWebDownload as String,
                                       kLSQuarantineAgentNameKey as String: "Haris",
                                       kLSQuarantineDataURLKey as String: source]
        try file.setResourceValues(values)
    }

    func reveal(_ path: String) {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }
}

extension DiskBreakdownFile {
    /// The downloads list, beside Haris's other records.
    static var downloads: DiskBreakdownFile {
        DiskBreakdownFile(url: live.url.deletingLastPathComponent().appendingPathComponent("downloads.json"))
    }
}

extension DownloadsEnvironment {
    /// `notifications` is the app's one notification service, shared with Alerts.
    static func live(notifications: NotificationService) -> DownloadsEnvironment {
        DownloadsEnvironment(transport: URLSessionDownloadTransport(), files: LiveDownloadFiles.live,
                             persistence: DiskBreakdownFile.downloads, notifications: notifications)
    }
}

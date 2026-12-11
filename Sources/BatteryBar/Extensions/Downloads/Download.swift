import Foundation

/// One download in the Downloads list (Issue #219). Saved between launches;
/// one that was running is saved as paused.
struct Download: Codable, Equatable {
    enum State: Codable, Equatable {
        case running, paused, done
        /// Stopped on its own, with the reason the owner sees.
        case failed(String)
    }
    let id: String
    let url: URL
    var name: String
    /// Bytes in Haris's unfinished part, or the finished file's size.
    var received: Int64 = 0
    /// The whole size, once the server has said it.
    var total: Int64?
    var state: State = .running
    /// The server's ETag or Last-Modified: a resume continues only the same file.
    var validator: String?
    /// Where the finished file was put.
    var savedPath: String?
    /// The server couldn't continue, so the download started over.
    var startedOver = false
}

/// The links the Downloads view accepts: https with a host. Plain http is refused:
/// Apple's App Transport Security blocks it, and anyone on the network could change the file.
enum DownloadLink {
    static func parse(_ text: String) -> URL? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed), url.scheme?.lowercased() == "https",
              let host = url.host, !host.isEmpty else { return nil }
        return url
    }
}

/// File names for downloads: safe to put in the Downloads folder, never over another file.
enum DownloadName {
    /// The server's name, else the link's last part, else "download": one plain
    /// file name with no folders, no leading dot and no colon.
    static func safe(_ suggested: String?, url: URL) -> String {
        for candidate in [suggested, url.lastPathComponent] {
            guard let candidate else { continue }
            var name = candidate.split(separator: "/").last.map(String.init) ?? ""
            name = String(name.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }.map(Character.init))
            name = name.replacingOccurrences(of: ":", with: "-")
            while let first = name.first, first == "." || first.isWhitespace { name.removeFirst() }
            name = name.trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty else { continue }
            if name.count > 150 {
                let ext = (name as NSString).pathExtension
                let keep = ext.isEmpty || ext.count > 20 ? "" : ".\(ext)"
                name = String(name.prefix(150 - keep.count)) + keep
            }
            return name
        }
        return "download"
    }
    /// The first of name, "name (1)", "name (2)"… that isn't taken.
    static func free(_ name: String, taken: (String) -> Bool) -> String {
        guard taken(name) else { return name }
        let ext = (name as NSString).pathExtension
        let base = (name as NSString).deletingPathExtension
        for number in 1...10_000 {
            let candidate = ext.isEmpty ? "\(base) (\(number))" : "\(base) (\(number)).\(ext)"
            if !taken(candidate) { return candidate }
        }
        return "\(base) \(UUID().uuidString)" + (ext.isEmpty ? "" : ".\(ext)")
    }
}

/// What a server's answer means for a request that asked to start at `from`.
enum DownloadAnswer: Equatable {
    /// The whole file from its first byte: the part is emptied first.
    case fresh(total: Int64?)
    /// The rest of the same file: the part is kept and continued.
    case continues(total: Int64?)
    /// The answer can't continue the part; ask again from the start.
    case restart
    /// The server refused, with its HTTP status.
    case refused(Int)
    /// The link opens a web page (such as a video site), not a file.
    case webPage

    static func read(status: Int, contentRange: String?, contentLength: Int64?, from: Int64) -> DownloadAnswer {
        switch status {
        case 200:
            return .fresh(total: contentLength)
        case 206:
            // "bytes 50-99/100": continued only from exactly where the part stopped.
            guard let range = ContentRange(contentRange), range.start == from else { return .restart }
            return .continues(total: range.total)
        case 416:
            return .restart
        default:
            return .refused(status)
        }
    }
}

/// A 206 answer's Content-Range, read strictly: "bytes start-end/total". With "*" the
/// whole size is unknown, so nothing could prove the file arrived whole: not used.
struct ContentRange: Equatable {
    let start: Int64
    let end: Int64
    let total: Int64

    init?(_ header: String?) {
        guard let header = header?.trimmingCharacters(in: .whitespaces), header.lowercased().hasPrefix("bytes ") else { return nil }
        let parts = header.dropFirst(6).split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        let bounds = parts[0].split(separator: "-", omittingEmptySubsequences: false)
        guard bounds.count == 2, let start = Int64(bounds[0].trimmingCharacters(in: .whitespaces)),
              let end = Int64(bounds[1].trimmingCharacters(in: .whitespaces)),
              start >= 0, end >= start, end < Int64.max else { return nil }
        guard let whole = Int64(parts[1].trimmingCharacters(in: .whitespaces)), whole > end else { return nil }
        total = whole
        self.start = start
        self.end = end
    }
}

/// What a resume may send as If-Range (RFC 9110): a strong ETag, or with no ETag at
/// all a Last-Modified at least a second older than the answer's Date. Anything
/// else can't prove the file is the same, so the download starts over instead.
enum DownloadValidator {
    static func pick(etag: String?, lastModified: String?, date: String?) -> String? {
        if let etag = etag?.trimmingCharacters(in: .whitespaces), !etag.isEmpty {
            return etag.hasPrefix("W/") ? nil : etag
        }
        guard let lastModified, let date, let modified = httpDate(lastModified), let answered = httpDate(date),
              answered.timeIntervalSince(modified) >= 1 else { return nil }
        return lastModified
    }
    private static func httpDate(_ text: String) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return formatter.date(from: text.trimmingCharacters(in: .whitespaces))
    }
}

/// The words the Downloads view shows.
enum DownloadFormat {
    static func size(_ bytes: Int64) -> String { Fmt.bytes(UInt64(max(0, bytes))) }

    static func line(_ download: Download, speed: Double?) -> String {
        let sizes = download.total.map { "\(size(download.received)) of \(size($0))" } ?? size(download.received)
        let over = download.startedOver ? "Started over, the server can't resume" : nil
        switch download.state {
        case .done:
            return "Done · \(size(download.received))"
        case .failed(let reason):
            return "Stopped: \(reason)"
        case .paused:
            return (["Paused", over, sizes] as [String?]).compactMap { $0 }.joined(separator: " · ")
        case .running:
            if download.received == 0, speed == nil, over == nil { return "Starting…" }
            var parts = [over, sizes]
            if let speed, speed > 0 {
                parts.append(Fmt.rate(speed))
                if let total = download.total, total > download.received {
                    parts.append(timeLeft(Double(total - download.received) / speed))
                }
            }
            return parts.compactMap { $0 }.joined(separator: " · ")
        }
    }

    static func timeLeft(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds < 360_000 else { return "a long time left" }
        let whole = max(1, Int(seconds.rounded(.up)))
        if whole < 60 { return "\(whole) s left" }
        if whole < 3_600 { return "\((whole + 59) / 60) min left" }
        var hours = whole / 3_600
        var minutes = (whole % 3_600 + 59) / 60
        if minutes == 60 { hours += 1; minutes = 0 }
        return minutes == 0 ? "\(hours) h left" : "\(hours) h \(minutes) min left"
    }

    static func refusal(_ status: Int) -> String {
        switch status {
        case 404, 410: return "The file isn't on the server (error \(status))"
        case 401, 403: return "The server didn't allow it (error \(status))"
        default: return "The server answered with error \(status)"
        }
    }
}

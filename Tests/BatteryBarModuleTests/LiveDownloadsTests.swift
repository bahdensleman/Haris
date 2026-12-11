import XCTest
@testable import BatteryBar

/// Issue #219: the live network and file sides. The network is an in-process
/// URLProtocol (nothing leaves the Mac) and the folders are a temporary folder.
final class LiveDownloadsTests: XCTestCase {
    /// Answers every request in the process; never reaches the network.
    final class Server: URLProtocol {
        struct Answer {
            var status = 200; var headers: [String: String] = [:]; var body = Data(); var error: URLError?
            /// False: the body never ends, as on a slow network.
            var finish = true
        }
        private static let lock = NSLock()
        private static var answer = Answer()
        private static var requests: [URLRequest] = []
        static func set(_ value: Answer) { lock.lock(); answer = value; requests = []; lock.unlock() }
        static var seen: [URLRequest] { lock.lock(); defer { lock.unlock() }; return requests }
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() {
            Self.lock.lock(); Self.requests.append(request); let answer = Self.answer; Self.lock.unlock()
            if let error = answer.error { return client?.urlProtocol(self, didFailWithError: error) ?? () }
            let response = HTTPURLResponse(url: request.url!, statusCode: answer.status, httpVersion: "HTTP/1.1", headerFields: answer.headers)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: answer.body)
            if answer.finish { client?.urlProtocolDidFinishLoading(self) }
        }
        override func stopLoading() {}
    }

    private var folder: URL!
    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("haris-downloads-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: folder) }

    private func transport() -> URLSessionDownloadTransport {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [Server.self]
        return URLSessionDownloadTransport(configuration: configuration)
    }
    /// Runs one request to its end and returns what it reported.
    private func fetch(_ answer: Server.Answer, part: URL, from: Int64 = 0, validator: String? = nil) -> [DownloadEvent] {
        Server.set(answer)
        var events: [DownloadEvent] = []
        let ended = expectation(description: "ended")
        let connection = transport().fetch(URL(string: "https://example.com/files/file.bin")!, into: part, from: from, validator: validator) {
            XCTAssertTrue(Thread.isMainThread, "Reported on the main thread")
            events.append($0)
            switch $0 {
            case .finished, .failed, .answered(.refused, _, _), .answered(.restart, _, _), .answered(.webPage, _, _): ended.fulfill()
            default: break
            }
        }
        wait(for: [ended], timeout: 5)
        _ = connection
        return events
    }
    private func text(_ url: URL) -> String? { (try? Data(contentsOf: url)).map { String(decoding: $0, as: UTF8.self) } }

    func testAWholeFileIsWrittenIntoThePart() {
        let part = folder.appendingPathComponent("parts/d1.part")
        let events = fetch(.init(headers: ["Content-Length": "10", "ETag": "\"v1\""], body: Data("helloworld".utf8)), part: part)
        XCTAssertEqual(events.first, .answered(.fresh(total: 10), name: "file.bin", validator: "\"v1\""))
        XCTAssertEqual(events.last, .finished)
        XCTAssertTrue(events.contains(.progress(10)), "\(events)")
        XCTAssertEqual(text(part), "helloworld")
        XCTAssertNil(Server.seen.first?.value(forHTTPHeaderField: "Range"), "A first request asks for the whole file")
        XCTAssertEqual(Server.seen.first?.value(forHTTPHeaderField: "Accept-Encoding"), "identity", "Bytes counted as stored")
    }

    func testTheServersOwnNameIsPassedOn() {
        let part = folder.appendingPathComponent("d1.part")
        let events = fetch(.init(headers: ["Content-Disposition": "attachment; filename=\"Setup.dmg\"", "Content-Length": "1"], body: Data("x".utf8)), part: part)
        XCTAssertEqual(events.first, .answered(.fresh(total: 1), name: "Setup.dmg", validator: nil))
    }

    func testAResumeAsksForTheRestAndContinuesThePart() throws {
        let part = folder.appendingPathComponent("d1.part")
        try Data("helloXX".utf8).write(to: part)
        let events = fetch(.init(status: 206, headers: ["Content-Range": "bytes 5-9/10", "Content-Length": "5"], body: Data("world".utf8)),
                           part: part, from: 5, validator: "\"v1\"")
        XCTAssertEqual(Server.seen.first?.value(forHTTPHeaderField: "Range"), "bytes=5-")
        XCTAssertEqual(Server.seen.first?.value(forHTTPHeaderField: "If-Range"), "\"v1\"", "Only the same file")
        XCTAssertEqual(events.first, .answered(.continues(total: 10), name: "file.bin", validator: nil))
        XCTAssertEqual(events.last, .finished)
        XCTAssertEqual(text(part), "helloworld", "Bytes after where it stopped are replaced")
    }

    func testAPartThatWentMissingIsNotPadded() {
        let part = folder.appendingPathComponent("d1.part")
        let events = fetch(.init(status: 206, headers: ["Content-Range": "bytes 5-9/10"], body: Data("world".utf8)), part: part, from: 5)
        XCTAssertEqual(events, [.answered(.restart, name: "file.bin", validator: nil)], "Asked again from the start")
        XCTAssertFalse(FileManager.default.fileExists(atPath: part.path), "Nothing written")
    }

    func testAServerThatSendsTheWholeFileAgainEmptiesThePart() throws {
        let part = folder.appendingPathComponent("d1.part")
        try Data("hello".utf8).write(to: part)
        let events = fetch(.init(headers: ["Content-Length": "10"], body: Data("HELLOWORLD".utf8)), part: part, from: 5, validator: "\"v1\"")
        XCTAssertEqual(events.first, .answered(.fresh(total: 10), name: "file.bin", validator: nil))
        XCTAssertEqual(text(part), "HELLOWORLD")
    }

    func testACompressedAnswerIsNeitherContinuedNorTrusted() throws {
        let part = folder.appendingPathComponent("d1.part")
        let whole = fetch(.init(headers: ["Content-Length": "3", "ETag": "\"v1\"", "Content-Encoding": "gzip"], body: Data("abcd".utf8)), part: part)
        XCTAssertEqual(whole.first, .answered(.fresh(total: nil), name: "file.bin", validator: nil),
                       "Never resumed later, and the compressed length isn't the file's size")
        XCTAssertEqual(whole.last, .finished)
        try Data("hello".utf8).write(to: part)
        let rest = fetch(.init(status: 206, headers: ["Content-Range": "bytes 5-9/10", "Content-Encoding": "gzip"], body: Data("world".utf8)),
                         part: part, from: 5, validator: "\"v1\"")
        XCTAssertEqual(rest, [.answered(.restart, name: "file.bin", validator: nil)])
        XCTAssertEqual(text(part), "hello")
    }

    func testAWeakETagIsNotTrusted() {
        let events = fetch(.init(headers: ["Content-Length": "1", "ETag": "W/\"v1\""], body: Data("x".utf8)),
                           part: folder.appendingPathComponent("d1.part"))
        XCTAssertEqual(events.first, .answered(.fresh(total: 1), name: "file.bin", validator: nil))
    }

    func testAWebPageWritesNothing() {
        let part = folder.appendingPathComponent("d1.part")
        for type in ["text/html; charset=utf-8", "TEXT/HTML", "application/xhtml+xml"] {
            let events = fetch(.init(headers: ["Content-Type": type, "Content-Length": "15"], body: Data("<html></html>!!".utf8)), part: part)
            XCTAssertEqual(events, [.answered(.webPage, name: "file.bin", validator: nil)], type)
            XCTAssertFalse(FileManager.default.fileExists(atPath: part.path), "Nothing written for \(type)")
        }
        let file = fetch(.init(headers: ["Content-Type": "application/zip", "Content-Length": "2"], body: Data("PK".utf8)), part: part)
        XCTAssertEqual(file.last, .finished, "A file is still a file")
    }

    func testARefusalWritesNothing() throws {
        let part = folder.appendingPathComponent("d1.part")
        try Data("hello".utf8).write(to: part)
        let events = fetch(.init(status: 404, body: Data("Not found page".utf8)), part: part, from: 5)
        XCTAssertEqual(events, [.answered(.refused(404), name: "file.bin", validator: nil)])
        XCTAssertEqual(text(part), "hello", "The part is left as it was")
    }

    func testNetworkFailuresSayWhatHappened() {
        let part = folder.appendingPathComponent("d1.part")
        for (code, reason) in [(URLError.timedOut, "The server stopped answering"),
                               (.notConnectedToInternet, "Your Mac is offline"),
                               (.networkConnectionLost, "The connection dropped"),
                               (.cannotFindHost, "The server couldn't be found"),
                               (.badServerResponse, "The download couldn't continue")] {
            XCTAssertEqual(fetch(.init(error: URLError(code)), part: part).last, .failed(reason), "\(code)")
        }
    }

    func testNothingIsReportedAfterCancel() {
        Server.set(.init(body: Data("helloworld".utf8)))
        var events: [DownloadEvent] = []
        let connection = transport().fetch(URL(string: "https://example.com/a")!, into: folder.appendingPathComponent("d1.part"),
                                           from: 0, validator: nil) { events.append($0) }
        connection.cancel()
        let quiet = expectation(description: "quiet")
        quiet.isInverted = true
        wait(for: [quiet], timeout: 0.5)
        XCTAssertEqual(events, [])
    }

    func testNothingIsReportedAfterCancelEvenWhenItWasOnItsWay() {
        // A named type: URLSession then reports the answer without waiting to guess one.
        Server.set(.init(headers: ["Content-Length": "100", "Content-Type": "application/octet-stream"],
                         body: Data("hello".utf8), finish: false))
        var events: [DownloadEvent] = []
        var connection: DownloadConnection?
        let answered = expectation(description: "answered")
        connection = transport().fetch(URL(string: "https://example.com/a")!, into: folder.appendingPathComponent("d1.part"),
                                       from: 0, validator: nil) { event in
            events.append(event)
            guard case .answered = event else { return }
            // Meanwhile the first bytes' report is posted to the main thread.
            Thread.sleep(forTimeInterval: 0.3)
            connection?.cancel()
            answered.fulfill()
        }
        wait(for: [answered], timeout: 5)
        let quiet = expectation(description: "quiet")
        quiet.isInverted = true
        wait(for: [quiet], timeout: 0.5)
        XCTAssertEqual(events.count, 1, "\(events)")
    }

    // MARK: - Files

    private func files() throws -> LiveDownloadFiles {
        let files = LiveDownloadFiles(parts: folder.appendingPathComponent("parts"), downloads: folder.appendingPathComponent("Downloads"))
        try FileManager.default.createDirectory(at: files.parts, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: files.downloads, withIntermediateDirectories: true)
        return files
    }

    func testAFinishedFileNeverReplacesAnotherAndIsMarkedAsDownloaded() throws {
        let files = try files()
        try Data("old".utf8).write(to: files.downloads.appendingPathComponent("a.zip"))
        try Data("new".utf8).write(to: files.part(for: "d1"))
        let path = try files.deliver(part: "d1", name: "a.zip", source: URL(string: "https://example.com/a.zip")!)
        XCTAssertEqual(path, files.downloads.appendingPathComponent("a (1).zip").path)
        XCTAssertEqual(text(files.downloads.appendingPathComponent("a.zip")), "old", "The file already there stays")
        XCTAssertEqual(text(URL(fileURLWithPath: path)), "new")
        XCTAssertFalse(FileManager.default.fileExists(atPath: files.part(for: "d1").path), "Moved, not copied")
        XCTAssertGreaterThan(getxattr(path, "com.apple.quarantine", nil, 0, 0, 0), 0, "macOS checks it before it opens")
    }

    func testAMarkThatFailsLeavesNothingInDownloads() throws {
        var files = try files()
        files.mark = { _, _ in throw CocoaError(.fileWriteNoPermission) }
        try Data("new".utf8).write(to: files.part(for: "d1"))
        XCTAssertThrowsError(try files.deliver(part: "d1", name: "a.zip", source: URL(string: "https://example.com/a.zip")!))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: files.downloads.path), [], "No unmarked file")
        XCTAssertEqual(text(files.part(for: "d1")), "new", "The part stays")
    }

    func testRemovingAPartTouchesNothingElse() throws {
        let files = try files()
        try Data("part".utf8).write(to: files.part(for: "d1"))
        let outside = folder.appendingPathComponent("x.part")
        try Data("keep".utf8).write(to: outside)
        let finished = files.downloads.appendingPathComponent("d2.part")
        try Data("keep".utf8).write(to: finished)
        files.removePart(for: "d1")
        files.removePart(for: "../x")
        files.removePart(for: "../Downloads/d2")
        XCTAssertFalse(FileManager.default.fileExists(atPath: files.part(for: "d1").path))
        XCTAssertEqual(text(outside), "keep")
        XCTAssertEqual(text(finished), "keep")
    }
}

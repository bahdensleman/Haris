import XCTest
import AppKit
import BatteryBarCore
import BatteryBarPlatform
@testable import BatteryBar

/// Issue #219: the Downloads extension. A fake network, fake files,
/// a list kept in memory and fake notifications: nothing here reaches the
/// network, the owner's Downloads folder, preferences or Notification Center.
final class DownloadsTests: XCTestCase {
    final class Transport: DownloadTransport {
        final class Call: DownloadConnection {
            let url: URL, part: URL, from: Int64, validator: String?
            let events: (DownloadEvent) -> Void
            var cancelled = false
            init(url: URL, part: URL, from: Int64, validator: String?, events: @escaping (DownloadEvent) -> Void) {
                self.url = url; self.part = part; self.from = from; self.validator = validator; self.events = events
            }
            func cancel() { cancelled = true }
            func send(_ event: DownloadEvent) { events(event) }
        }
        var calls: [Call] = []
        var last: Call? { calls.last }
        func fetch(_ url: URL, into part: URL, from: Int64, validator: String?,
                   events: @escaping (DownloadEvent) -> Void) -> DownloadConnection {
            let call = Call(url: url, part: part, from: from, validator: validator, events: events)
            calls.append(call)
            return call
        }
    }
    final class Files: DownloadFiles {
        var taken: Set<String> = []
        var removed: [String] = []
        var delivered: [(id: String, name: String, source: URL)] = []
        var revealed: [String] = []
        var failDeliver = false
        func part(for id: String) -> URL { URL(fileURLWithPath: "/HarisParts/\(id).part") }
        func removePart(for id: String) { removed.append(id) }
        func deliver(part id: String, name: String, source: URL) throws -> String {
            if failDeliver { throw CocoaError(.fileWriteNoPermission) }
            let free = DownloadName.free(name) { taken.contains($0) }
            taken.insert(free)
            delivered.append((id, free, source))
            return "/Downloads/\(free)"
        }
        func reveal(_ path: String) { revealed.append(path) }
    }
    final class Memory: DiskBreakdownPersistence {
        var data: Data?
        var saves = 0
        func load() throws -> Data? { data }
        func save(_ data: Data) throws { saves += 1; self.data = data }
    }

    final class Fixture {
        let transport = Transport()
        let files = Files()
        let memory = Memory()
        let notifications = AlertsControllerTests.FakeNotifications()
        var now = Date(timeIntervalSince1970: 2_000_000_000)
        var nextID = 0
        lazy var environment = DownloadsEnvironment(transport: transport, files: files, persistence: memory,
            notifications: notifications, now: { [unowned self] in now },
            newID: { [unowned self] in nextID += 1; return "d\(nextID)" })
        lazy var manager = make()
        init() { notifications.current = .authorized }
        func make() -> DownloadManager {
            let manager = DownloadManager(environment: environment)
            manager.load()
            return manager
        }
        func item(_ id: String) -> Download? { manager.items.first { $0.id == id } }
        /// Starts a download and has the server answer with the whole file.
        @discardableResult func started(_ link: String = "https://example.com/files/a.zip", total: Int64? = 10,
                                         validator: String? = "\"v1\"") -> String {
            XCTAssertEqual(manager.add(link), .started)
            let id = "d\(nextID)"
            transport.last?.send(.answered(.fresh(total: total), name: nil, validator: validator))
            return id
        }
    }

    private static let mb: Int64 = 1_000_000

    // MARK: - 2. Paste a link and Download

    func testOnlyWebLinksAreAccepted() {
        XCTAssertEqual(DownloadLink.parse("https://example.com/a.zip"), URL(string: "https://example.com/a.zip"))
        XCTAssertEqual(DownloadLink.parse("  https://example.com/a.zip \n"), URL(string: "https://example.com/a.zip"), "Trimmed")
        XCTAssertEqual(DownloadLink.parse("HTTPS://example.com/a.zip"), URL(string: "HTTPS://example.com/a.zip"))
        // Apple's App Transport Security blocks plain http, and anyone on the network could change the file.
        for text in ["", "example.com/a.zip", "http://example.com/a.zip", "ftp://example.com/a.zip", "file:///etc/passwd", "https://", "javascript:alert(1)",
                     "mailto:a@example.com", "https:///a.zip"] {
            XCTAssertNil(DownloadLink.parse(text), text)
        }
        let f = Fixture()
        XCTAssertEqual(f.manager.add("file:///etc/passwd"), .notALink)
        XCTAssertTrue(f.transport.calls.isEmpty, "Nothing is fetched")
        XCTAssertTrue(f.manager.items.isEmpty)
    }

    func testADownloadStartsInHarissOwnFolder() throws {
        let f = Fixture()
        XCTAssertEqual(f.manager.add("https://example.com/files/a.zip"), .started)
        let call = try XCTUnwrap(f.transport.last)
        XCTAssertEqual(call.url, URL(string: "https://example.com/files/a.zip"))
        XCTAssertEqual(call.part, URL(fileURLWithPath: "/HarisParts/d1.part"), "The unfinished part is Haris's own")
        XCTAssertEqual(call.from, 0)
        XCTAssertNil(call.validator)
        XCTAssertEqual(f.item("d1")?.name, "a.zip")
        XCTAssertEqual(f.item("d1")?.state, .running)
        XCTAssertGreaterThan(f.memory.saves, 0, "The list is saved")
    }

    func testFileNamesAreSafeAndNeverTakeAnotherFilesPlace() {
        let url = URL(string: "https://example.com/files/report%20final.pdf")!
        XCTAssertEqual(DownloadName.safe(nil, url: url), "report final.pdf")
        XCTAssertEqual(DownloadName.safe("Setup.dmg", url: url), "Setup.dmg", "The server's name comes first")
        XCTAssertEqual(DownloadName.safe(nil, url: URL(string: "https://example.com/")!), "download")
        XCTAssertEqual(DownloadName.safe("a:b.txt", url: url), "a-b.txt")
        for bad in ["../../etc/passwd", "/etc/passwd", "..", ".hidden", "a/b"] {
            let name = DownloadName.safe(bad, url: url)
            XCTAssertFalse(name.contains("/") || name.hasPrefix(".") || name.isEmpty, "\(bad) → \(name)")
        }
        XCTAssertEqual(DownloadName.free("a.zip") { _ in false }, "a.zip")
        XCTAssertEqual(DownloadName.free("a.zip") { ["a.zip", "a (1).zip"].contains($0) }, "a (2).zip")
        XCTAssertEqual(DownloadName.free("README") { $0 == "README" }, "README (1)")
        XCTAssertEqual(DownloadName.free("data.tar.gz") { $0 == "data.tar.gz" }, "data.tar (1).gz")
    }

    func testAFinishedFileGoesToTheDownloadsFolderUnderAFreeName() {
        let f = Fixture()
        f.files.taken = ["a.zip"]
        let id = f.started()
        f.transport.last?.send(.progress(10))
        f.transport.last?.send(.finished)
        XCTAssertEqual(f.files.delivered.map(\.id), [id])
        XCTAssertEqual(f.files.delivered.first?.source, URL(string: "https://example.com/files/a.zip"), "Marked with where it came from")
        XCTAssertEqual(f.item(id)?.state, .done)
        XCTAssertEqual(f.item(id)?.savedPath, "/Downloads/a (1).zip", "The file already there stays")
        XCTAssertTrue(f.files.removed.isEmpty)
    }

    func testTheServersNameIsUsedWhenItGivesOne() {
        let f = Fixture()
        XCTAssertEqual(f.manager.add("https://example.com/get?id=7"), .started)
        f.transport.last?.send(.answered(.fresh(total: 4), name: "Setup.dmg", validator: nil))
        XCTAssertEqual(f.item("d1")?.name, "Setup.dmg")
    }

    func testAFileThatCannotBeSavedStopsWithAReason() {
        let f = Fixture()
        f.files.failDeliver = true
        let id = f.started()
        f.transport.last?.send(.progress(10))
        f.transport.last?.send(.finished)
        XCTAssertEqual(f.item(id)?.state, .failed("Couldn't save it to your Downloads folder"))
    }

    func testAFileThatEndsShortIsNotDelivered() {
        let f = Fixture()
        let id = f.started(total: 10)
        f.transport.last?.send(.progress(6))
        f.transport.last?.send(.finished)
        XCTAssertTrue(f.files.delivered.isEmpty)
        XCTAssertEqual(f.item(id)?.state, .failed("The connection ended before the whole file arrived"))
        XCTAssertEqual(f.item(id)?.received, 6, "Kept for a resume")
    }

    // MARK: - 3. The list

    func testTheListShowsSizeProgressSpeedAndTimeLeft() throws {
        let f = Fixture()
        let id = f.started(total: 400 * Self.mb)
        f.now = f.now.addingTimeInterval(1)
        f.transport.last?.send(.progress(8_200_000))
        let speed = f.manager.speed(id)
        XCTAssertEqual(speed ?? 0, 8_200_000, accuracy: 1)
        XCTAssertEqual(f.item(id)?.received, 8_200_000)
        XCTAssertEqual(DownloadFormat.line(try XCTUnwrap(f.item(id)), speed: speed), "8.2 MB of 400 MB · 8.2 MB/s · 48 s left")
    }

    func testTheLineForEachState() {
        let url = URL(string: "https://example.com/a")!
        var d = Download(id: "x", url: url, name: "a")
        d.received = 8_200_000
        XCTAssertEqual(DownloadFormat.line(d, speed: 8_200_000), "8.2 MB · 8.2 MB/s", "Size not known yet")
        d.received = 200 * Self.mb; d.total = 440 * Self.mb
        XCTAssertEqual(DownloadFormat.line(d, speed: 1_000_000), "200 MB of 440 MB · 1.0 MB/s · 4 min left")
        d.total = 8_000 * Self.mb
        XCTAssertEqual(DownloadFormat.line(d, speed: 1_000_000), "200 MB of 8 GB · 1.0 MB/s · 2 h 10 min left")
        d.received = 0; d.total = nil
        XCTAssertEqual(DownloadFormat.line(d, speed: nil), "Starting…")
        d.received = 1_300_000_000; d.total = 2_000_000_000; d.state = .paused
        XCTAssertEqual(DownloadFormat.line(d, speed: nil), "Paused · 1.3 GB of 2 GB")
        d.startedOver = true
        XCTAssertEqual(DownloadFormat.line(d, speed: nil), "Paused · Started over, the server can't resume · 1.3 GB of 2 GB")
        d.startedOver = false
        d.received = 12_000_000; d.state = .done
        XCTAssertEqual(DownloadFormat.line(d, speed: nil), "Done · 12 MB")
        d.state = .failed("The server stopped answering")
        XCTAssertEqual(DownloadFormat.line(d, speed: nil), "Stopped: The server stopped answering")
    }

    func testPauseResumeAndCancel() throws {
        let f = Fixture()
        let id = f.started()
        f.transport.last?.send(.progress(4))
        let first = try XCTUnwrap(f.transport.last)
        f.manager.pause(id)
        XCTAssertTrue(first.cancelled)
        XCTAssertEqual(f.item(id)?.state, .paused)
        XCTAssertNil(f.manager.speed(id))
        first.send(.progress(9))
        XCTAssertEqual(f.item(id)?.received, 4, "A paused request reports nothing more")

        XCTAssertTrue(f.manager.resume(id))
        let second = try XCTUnwrap(f.transport.last)
        XCTAssertFalse(second === first)
        XCTAssertEqual(second.from, 4, "Continues where it stopped")
        XCTAssertEqual(second.validator, "\"v1\"", "Only while the server's file is the same")
        XCTAssertEqual(f.item(id)?.state, .running)

        f.manager.remove(id)
        XCTAssertTrue(second.cancelled)
        XCTAssertEqual(f.files.removed, [id], "Haris's own unfinished part goes")
        XCTAssertTrue(f.manager.items.isEmpty)
    }

    func testRemovingAFinishedDownloadKeepsItsFile() {
        let f = Fixture()
        let id = f.started()
        f.transport.last?.send(.progress(10))
        f.transport.last?.send(.finished)
        f.manager.reveal(id)
        XCTAssertEqual(f.files.revealed, ["/Downloads/a.zip"], "Show in Finder")
        f.manager.remove(id)
        XCTAssertTrue(f.manager.items.isEmpty)
        XCTAssertTrue(f.files.removed.isEmpty, "The finished file is never touched")
    }

    // MARK: - 4. Resume

    func testHowAServersAnswerIsRead() {
        XCTAssertEqual(DownloadAnswer.read(status: 200, contentRange: nil, contentLength: 100, from: 0), .fresh(total: 100))
        XCTAssertEqual(DownloadAnswer.read(status: 200, contentRange: nil, contentLength: nil, from: 0), .fresh(total: nil))
        XCTAssertEqual(DownloadAnswer.read(status: 200, contentRange: nil, contentLength: 100, from: 50), .fresh(total: 100),
                       "The server ignored the range: the whole file again")
        XCTAssertEqual(DownloadAnswer.read(status: 206, contentRange: "bytes 50-99/100", contentLength: 50, from: 50), .continues(total: 100))
        XCTAssertEqual(DownloadAnswer.read(status: 206, contentRange: "bytes 50-99/*", contentLength: 50, from: 50), .restart,
                       "The whole size unknown: nothing could prove the file arrived whole")
        for bad in ["bytes 50-40/100", "bytes 50-99/60", "bytes 50-9223372036854775807/*", "bytes abc", "items 50-99/100",
                    "bytes 50-99", "bytes -50-99/100"] {
            XCTAssertEqual(DownloadAnswer.read(status: 206, contentRange: bad, contentLength: 50, from: 50), .restart, bad)
        }
        XCTAssertEqual(DownloadAnswer.read(status: 206, contentRange: "bytes 0-99/100", contentLength: 100, from: 50), .restart,
                       "Not where the part stopped")
        XCTAssertEqual(DownloadAnswer.read(status: 206, contentRange: nil, contentLength: 50, from: 50), .restart)
        XCTAssertEqual(DownloadAnswer.read(status: 416, contentRange: "bytes */100", contentLength: nil, from: 150), .restart)
        XCTAssertEqual(DownloadAnswer.read(status: 404, contentRange: nil, contentLength: nil, from: 0), .refused(404))
        XCTAssertEqual(DownloadAnswer.read(status: 500, contentRange: nil, contentLength: nil, from: 0), .refused(500))
        XCTAssertEqual(DownloadAnswer.read(status: 304, contentRange: nil, contentLength: nil, from: 0), .refused(304))
    }

    func testOnlyAValidatorThatProvesTheSameFileIsKept() {
        let date = "Tue, 20 Oct 2026 10:00:10 GMT"
        XCTAssertEqual(DownloadValidator.pick(etag: "\"v1\"", lastModified: nil, date: nil), "\"v1\"")
        XCTAssertNil(DownloadValidator.pick(etag: "W/\"v1\"", lastModified: nil, date: nil), "A weak ETag")
        XCTAssertNil(DownloadValidator.pick(etag: "W/\"v1\"", lastModified: "Tue, 20 Oct 2026 10:00:00 GMT", date: date),
                     "With an ETag, a date is never used")
        XCTAssertEqual(DownloadValidator.pick(etag: nil, lastModified: "Tue, 20 Oct 2026 10:00:00 GMT", date: date),
                       "Tue, 20 Oct 2026 10:00:00 GMT")
        XCTAssertNil(DownloadValidator.pick(etag: nil, lastModified: "Tue, 20 Oct 2026 10:00:10 GMT", date: date),
                     "Changed within the answer's second")
        XCTAssertNil(DownloadValidator.pick(etag: nil, lastModified: "Tue, 20 Oct 2026 10:00:00 GMT", date: nil))
        XCTAssertNil(DownloadValidator.pick(etag: nil, lastModified: nil, date: nil))
    }

    func testWithoutAValidatorAResumeStartsOverAndSaysSo() throws {
        let f = Fixture()
        let id = f.started(validator: nil)
        f.transport.last?.send(.progress(5))
        f.manager.pause(id)
        XCTAssertTrue(f.manager.resume(id))
        let call = try XCTUnwrap(f.transport.last)
        XCTAssertEqual(call.from, 0, "Nothing proves the server's file is the same")
        XCTAssertNil(call.validator)
        XCTAssertEqual(f.item(id)?.received, 0)
        XCTAssertEqual(f.item(id)?.startedOver, true)
    }

    func testAnAnswerThatCantBeUsedFromTheStartStops() {
        let f = Fixture()
        XCTAssertEqual(f.manager.add("https://example.com/a.zip"), .started)
        let calls = f.transport.calls.count
        f.transport.last?.send(.answered(.restart, name: nil, validator: nil))
        XCTAssertEqual(f.transport.calls.count, calls, "Not asked again and again")
        XCTAssertEqual(f.item("d1")?.state, .failed("The server's answer couldn't be used"))
    }

    func testAResumeTheServerAllowsContinues() {
        let f = Fixture()
        let id = f.started()
        f.transport.last?.send(.progress(5))
        f.manager.pause(id)
        f.manager.resume(id)
        f.transport.last?.send(.answered(.continues(total: 10), name: nil, validator: "\"v1\""))
        XCTAssertEqual(f.item(id)?.received, 5)
        XCTAssertEqual(f.item(id)?.startedOver, false)
    }

    func testWhenTheServerCannotResumeItStartsOverAndSaysSo() throws {
        let f = Fixture()
        let id = f.started()
        f.transport.last?.send(.progress(5))
        f.manager.pause(id)
        f.manager.resume(id)
        f.transport.last?.send(.answered(.fresh(total: 10), name: nil, validator: "\"v2\""))
        XCTAssertEqual(f.item(id)?.received, 0, "The part was emptied")
        XCTAssertEqual(f.item(id)?.startedOver, true)
        XCTAssertEqual(f.item(id)?.validator, "\"v2\"")
        XCTAssertTrue(DownloadFormat.line(try XCTUnwrap(f.item(id)), speed: nil).hasPrefix("Started over, the server can't resume"))

        // An answer that can't continue the part: asked again from the start.
        f.transport.last?.send(.progress(3))
        f.manager.pause(id)
        f.manager.resume(id)
        let asked = f.transport.calls.count
        f.transport.last?.send(.answered(.restart, name: nil, validator: nil))
        XCTAssertEqual(f.transport.calls.count, asked + 1)
        let again = try XCTUnwrap(f.transport.last)
        XCTAssertEqual(again.from, 0)
        XCTAssertNil(again.validator)
        XCTAssertEqual(f.item(id)?.state, .running)
        XCTAssertEqual(f.item(id)?.startedOver, true)
    }

    func testUnfinishedDownloadsStayPausedAfterQuitting() throws {
        let f = Fixture()
        let running = f.started("https://example.com/a.zip")
        f.transport.last?.send(.progress(5))
        let paused = f.started("https://example.com/b.zip")
        f.manager.pause(paused)
        let done = f.started("https://example.com/c.zip")
        f.transport.last?.send(.progress(10))
        f.transport.last?.send(.finished)
        f.manager.shutdown()
        XCTAssertTrue(f.transport.calls.first?.cancelled == true, "Quitting stops the request")

        let next = f.make()
        XCTAssertEqual(next.items.map(\.id), [running, paused, done], "Same list, same order")
        XCTAssertEqual(next.items.map(\.state), [.paused, .paused, .done])
        XCTAssertEqual(next.items.first?.received, 5)
        let calls = f.transport.calls.count
        XCTAssertTrue(next.resume(running))
        XCTAssertEqual(f.transport.calls.count, calls + 1)
        XCTAssertEqual(f.transport.last?.from, 5)
    }

    func testAListSavedWhileRunningComesBackPaused() {
        let f = Fixture()
        let id = f.started()
        f.transport.last?.send(.progress(5))
        // No quit: Haris ended without pausing it.
        XCTAssertEqual(f.make().items.map(\.state), [.paused])
        XCTAssertEqual(f.make().items.first?.id, id)
    }

    func testAListThatCannotBeReadStartsEmpty() {
        let f = Fixture()
        f.memory.data = Data("not json".utf8)
        XCTAssertTrue(f.make().items.isEmpty)
    }

    // MARK: - 5. Notifications

    func testFinishingAndStoppingAreNotified() {
        let f = Fixture()
        let a = f.started("https://example.com/a.zip")
        f.transport.last?.send(.progress(10))
        f.transport.last?.send(.finished)
        XCTAssertEqual(f.notifications.posts.last?.title, "Download finished")
        XCTAssertEqual(f.notifications.posts.last?.body, "a.zip")
        XCTAssertEqual(f.notifications.posts.last?.identifier, "download.\(a)")

        let b = f.started("https://example.com/b.zip")
        f.transport.last?.send(.failed("The server stopped answering"))
        XCTAssertEqual(f.item(b)?.state, .failed("The server stopped answering"))
        XCTAssertEqual(f.notifications.posts.last?.title, "Download stopped")
        XCTAssertEqual(f.notifications.posts.last?.body, "b.zip: The server stopped answering")

        XCTAssertEqual(f.manager.add("https://example.com/c.zip"), .started)
        f.transport.last?.send(.answered(.refused(404), name: nil, validator: nil))
        XCTAssertEqual(f.item("d3")?.state, .failed("The file isn't on the server (error 404)"))
        XCTAssertEqual(f.notifications.posts.last?.body, "c.zip: The file isn't on the server (error 404)")

        let posts = f.notifications.posts.count
        let d = f.started("https://example.com/d.zip")
        f.manager.pause(d)
        f.manager.remove(d)
        XCTAssertEqual(f.notifications.posts.count, posts, "The owner's own pause and cancel are not notified")
    }

    func testAWebPageIsNotSavedAsAFile() throws {
        let f = Fixture()
        XCTAssertEqual(f.manager.add("https://www.example.com/watch?v=abc"), .started)
        f.transport.last?.send(.answered(.webPage, name: "watch", validator: nil))
        XCTAssertEqual(f.item("d1")?.state, .failed("This link opens a web page, not a file"))
        XCTAssertEqual(f.transport.calls.count, 1, "Not asked again")
        XCTAssertTrue(f.files.delivered.isEmpty)
        XCTAssertEqual(f.notifications.posts.last?.body, "watch: This link opens a web page, not a file")
        XCTAssertEqual(DownloadFormat.line(try XCTUnwrap(f.item("d1")), speed: nil), "Stopped: This link opens a web page, not a file")
    }

    func testWhatTheServersRefusalsSay() {
        XCTAssertEqual(DownloadFormat.refusal(404), "The file isn't on the server (error 404)")
        XCTAssertEqual(DownloadFormat.refusal(410), "The file isn't on the server (error 410)")
        XCTAssertEqual(DownloadFormat.refusal(403), "The server didn't allow it (error 403)")
        XCTAssertEqual(DownloadFormat.refusal(401), "The server didn't allow it (error 401)")
        XCTAssertEqual(DownloadFormat.refusal(503), "The server answered with error 503")
    }

    func testPermissionIsAskedOnceWhenItWasNeverAsked() {
        let f = Fixture()
        f.notifications.current = .notDetermined
        XCTAssertEqual(f.manager.add("https://example.com/a.zip"), .started)
        XCTAssertEqual(f.notifications.requests, 1)
        XCTAssertEqual(f.manager.add("https://example.com/b.zip"), .started)
        XCTAssertEqual(f.notifications.requests, 1, "Answered already")

        let g = Fixture()
        g.notifications.current = .denied
        XCTAssertEqual(g.manager.add("https://example.com/a.zip"), .started)
        XCTAssertEqual(g.notifications.requests, 0, "A no stays a no")
    }

    // MARK: - 6. The app

    func testTheAppReadsTheSavedListAndGivesItToTheWindow() throws {
        let f = Fixture()
        _ = f.started()
        f.manager.shutdown()
        let runtime = MenuMonitoringRuntime(service: MonitoringService(sources: [], clock: { 0 }), startPulse: { _ in {} }, clock: { 0 })
        defer { runtime.shutdown() }
        let window = MainWindowController.compose(host: .init(configureAccessory: {}, createWindow: { _ in },
            showAndActivate: {}, hideWindow: {}), runtime: runtime, clock: { 0 }, deliverOnMain: { $0() })
        defer { window.shutdown() }
        let manager = DownloadManager(environment: f.environment)
        let app = AppDelegate(preferences: PreferencesStore(persistence: FakePreferencesStorage(PreferencesSchema())),
                              runtime: runtime, controllers: [], mainWindow: window, downloads: manager)
        try app.startMonitoring()
        defer { (app.topbarCommands as? TopbarController)?.shutdown() }
        XCTAssertEqual(manager.items.map(\.state), [.paused], "Read at launch")
        XCTAssertTrue(window.downloads === manager, "The Extensions page shows the app's downloads")
    }

    func testTheAppPausesItAtQuit() throws {
        let runtime = MenuMonitoringRuntime(service: MonitoringService(sources: [], clock: { 0 }), startPulse: { _ in {} }, clock: { 0 })
        defer { runtime.shutdown() }
        let quitting = Fixture()
        let other = DownloadManager(environment: quitting.environment)
        let app2 = AppDelegate(preferences: PreferencesStore(persistence: FakePreferencesStorage(PreferencesSchema())),
                               runtime: runtime, controllers: [], downloads: other)
        try app2.startMonitoring()
        defer { (app2.topbarCommands as? TopbarController)?.shutdown() }
        XCTAssertEqual(other.add("https://example.com/a.zip"), .started)
        app2.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))
        XCTAssertTrue(quitting.transport.last?.cancelled == true, "Quitting pauses it")
        XCTAssertEqual(quitting.make().items.map(\.state), [.paused])
    }
}

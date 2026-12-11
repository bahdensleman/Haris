import XCTest
import Darwin
@testable import BatteryBar

/// Issue #391: Full Disk Access is found on macOS 27, where the person's own
/// TCC.db is refused and CloudTabs.db exists only with iCloud tabs. Every probe
/// here sees an injected reader and lister: nothing opens the owner's files,
/// their privacy settings or any folder that could ask. The live readers are
/// tried only on files this test makes in a temporary folder.
final class FullDiskAccessProbeTests: XCTestCase {
    private let home = "/Users/someone"
    private let systemTCC = "/Library/Application Support/com.apple.TCC/TCC.db"
    private let timeMachine = "/Library/Preferences/com.apple.TimeMachine.plist"
    private var safari: String { home + "/Library/Safari" }
    private var mail: String { home + "/Library/Mail" }
    private var userTCC: String { home + "/Library/Application Support/com.apple.TCC/TCC.db" }
    private var cloudTabs: String { home + "/Library/Safari/CloudTabs.db" }
    private let sqlite = Array("SQLite format 3\0".utf8) + [0x10, 0x00, 0x01, 0x01]

    private struct Run {
        var granted: Bool
        /// Every path asked for, files and folders, in order.
        var requested: [String]
        /// The byte counts asked for each file.
        var counts: [String: Int]
    }

    /// Anything not named is missing (ENOENT).
    private func probe(files: [String: FullDiskAccess.FileRead] = [:],
                       folders: [String: FullDiskAccess.Listing] = [:]) -> Run {
        var requested: [String] = []
        var counts: [String: Int] = [:]
        let granted = FullDiskAccess.granted(home: home, readFile: { path, count in
            requested.append(path)
            counts[path] = count
            guard let answer = files[path] else { return .failed(ENOENT) }
            // A real read never returns more than it was asked for.
            if case .read(let bytes) = answer { return .read(Array(bytes.prefix(count))) }
            return answer
        }, listDirectory: { path in
            requested.append(path)
            return folders[path] ?? .failed(ENOENT)
        })
        return Run(granted: granted, requested: requested, counts: counts)
    }

    // MARK: - macOS 27

    func testTheSystemTCCDatabaseWithItsHeaderMeansAccess() {
        // The owner's Mac: their own TCC.db refused, no CloudTabs.db, the system one readable.
        let run = probe(files: [systemTCC: .read(sqlite), userTCC: .failed(EPERM)],
                        folders: [safari: .failed(EPERM), mail: .failed(EPERM)])
        XCTAssertTrue(run.granted, "macOS 27 with access granted")
        XCTAssertEqual(run.requested.first, systemTCC, "The cheapest proof is tried first")
        XCTAssertGreaterThanOrEqual(run.counts[systemTCC] ?? 0, 16, "Its 16-byte SQLite header is read")
    }

    func testTheSystemTCCDatabaseCountsOnlyWithTheRightHeader() {
        XCTAssertFalse(probe(files: [systemTCC: .read(Array("not a database at all".utf8))]).granted,
                       "Opened, but not the SQLite header")
        XCTAssertFalse(probe(files: [systemTCC: .read(Array(sqlite.prefix(10)))]).granted, "A short read isn't the header")
        XCTAssertFalse(probe(files: [systemTCC: .read([])]).granted, "Opened but nothing read")
        XCTAssertFalse(probe(files: [systemTCC: .failed(EIO)]).granted, "The read failed")
    }

    func testTheTimeMachinePreferencesMeanAccessWhenRead() {
        XCTAssertTrue(probe(files: [systemTCC: .read(Array("garbage!garbage!".utf8)), timeMachine: .read(Array("bplist00".utf8))]).granted,
                      "A wrong TCC header doesn't decide; the Time Machine file still can")
        XCTAssertTrue(probe(files: [systemTCC: .failed(EPERM), timeMachine: .read([0x3C])]).granted, "One byte is enough")
        let run = probe(files: [timeMachine: .read([0x3C])])
        XCTAssertGreaterThanOrEqual(run.counts[timeMachine] ?? 0, 1, "At least one byte is asked for")
        XCTAssertFalse(probe(files: [timeMachine: .read([])]).granted, "Opened but empty: nothing proves a read")
        XCTAssertFalse(probe(files: [timeMachine: .failed(EPERM)]).granted)
    }

    func testAListableSafariFolderMeansAccess() {
        XCTAssertTrue(probe(folders: [safari: .listed]).granted)
        XCTAssertTrue(probe(files: [systemTCC: .failed(EPERM), timeMachine: .failed(EPERM)], folders: [safari: .listed]).granted)
    }

    func testAListableMailFolderMeansAccess() {
        XCTAssertTrue(probe(folders: [mail: .listed]).granted)
        XCTAssertTrue(probe(folders: [safari: .failed(EPERM), mail: .listed]).granted)
    }

    func testTheOldProbesStillCount() {
        XCTAssertTrue(probe(files: [userTCC: .read([])]).granted, "The person's own TCC.db, opened, as before")
        XCTAssertTrue(probe(files: [cloudTabs: .read([])]).granted, "CloudTabs.db, opened, as before")
    }

    // MARK: - Nothing proves access

    func testEverythingRefusedMeansNoAccess() {
        let files = [systemTCC, timeMachine, userTCC, cloudTabs].reduce(into: [String: FullDiskAccess.FileRead]()) { $0[$1] = .failed(EPERM) }
        let run = probe(files: files, folders: [safari: .failed(EPERM), mail: .failed(EPERM)])
        XCTAssertFalse(run.granted)
        XCTAssertEqual(Set(run.requested), Set([systemTCC, timeMachine, safari, mail, userTCC, cloudTabs]),
                       "Every probe is tried before giving up")
        XCTAssertFalse(probe(files: files.mapValues { _ in .failed(EACCES) }, folders: [safari: .failed(EACCES)]).granted)
    }

    func testEverythingMissingMeansNoAccess() {
        let run = probe()
        XCTAssertFalse(run.granted, "Nothing to prove access: treated as missing, so nothing prompts")
        XCTAssertEqual(run.requested.count, 6, "Six probes, all missing")
    }

    func testMissingAndRefusedTogetherMeanNoAccess() {
        XCTAssertFalse(probe(files: [systemTCC: .failed(EPERM), timeMachine: .failed(ENOENT), userTCC: .failed(EPERM)],
                             folders: [safari: .failed(ENOENT), mail: .failed(EPERM)]).granted)
        XCTAssertFalse(probe(files: [systemTCC: .failed(ENOENT), cloudTabs: .failed(EIO)],
                             folders: [safari: .failed(ENOTDIR), mail: .failed(ENOENT)]).granted)
    }

    func testAnEarlyRefusalDoesNotStopTheLaterProbes() {
        let run = probe(files: [systemTCC: .failed(EPERM), timeMachine: .failed(EPERM)],
                        folders: [safari: .failed(EPERM), mail: .listed])
        XCTAssertTrue(run.granted, "Mail decides after three refusals")
        XCTAssertEqual(run.requested, [systemTCC, timeMachine, safari, mail], "In order, stopping at the first proof")
    }

    // MARK: - Nothing that could ask

    func testNoProbeEntersAPlaceThatCouldAsk() {
        let forbidden = ["/Library/Containers", "/Library/Group Containers", "/Desktop", "/Documents", "/Downloads",
                         "/Library/CloudStorage", "/Library/Mobile Documents", "iCloud"]
        let run = probe()
        XCTAssertFalse(run.requested.isEmpty)
        for path in run.requested {
            for place in forbidden {
                XCTAssertFalse(path.contains(place), "\(path) lies under \(place), which can prompt")
            }
            for place in ProtectedPlaces.skipped(under: home) {
                XCTAssertFalse(path == place || path.hasPrefix(place + "/"), "\(path) lies in a protected place")
            }
        }
        XCTAssertEqual(Set(run.requested), Set([systemTCC, timeMachine, safari, mail, userTCC, cloudTabs]),
                       "Exactly the agreed probes")
    }

    // MARK: - The live readers, on files this test makes

    private func scratch() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("fda-probe-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
            try? FileManager.default.removeItem(at: url)
        }
        return url
    }

    func testTheLiveFileReaderReadsTheFirstBytes() throws {
        let folder = try scratch()
        let file = folder.appendingPathComponent("TCC.db")
        try Data(sqlite + Array(repeating: 0, count: 100)).write(to: file)
        XCTAssertEqual(FullDiskAccess.readFile(file.path, 16), .read(Array(sqlite.prefix(16))))
        XCTAssertEqual(FullDiskAccess.readFile(file.path, 1), .read([sqlite[0]]))
        XCTAssertEqual(FullDiskAccess.readFile(file.path, 0), .read([]), "Opened, nothing asked")
        let short = folder.appendingPathComponent("short")
        try Data([1, 2, 3]).write(to: short)
        XCTAssertEqual(FullDiskAccess.readFile(short.path, 16), .read([1, 2, 3]), "A short file reads short")
        XCTAssertEqual(FullDiskAccess.readFile(folder.appendingPathComponent("missing").path, 16), .failed(ENOENT))
        let locked = folder.appendingPathComponent("locked")
        try Data([1]).write(to: locked)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: locked.path)
        if getuid() != 0 { XCTAssertEqual(FullDiskAccess.readFile(locked.path, 1), .failed(EACCES)) }
    }

    func testTheLiveListerListsOneEntry() throws {
        let folder = try scratch()
        XCTAssertEqual(FullDiskAccess.listDirectory(folder.path), .listed, "Even an empty folder lists . and ..")
        XCTAssertEqual(FullDiskAccess.listDirectory(folder.appendingPathComponent("missing").path), .failed(ENOENT))
        let file = folder.appendingPathComponent("file")
        try Data([1]).write(to: file)
        XCTAssertEqual(FullDiskAccess.listDirectory(file.path), .failed(ENOTDIR))
        let locked = folder.appendingPathComponent("locked")
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: false)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: locked.path)
        if getuid() != 0 { XCTAssertEqual(FullDiskAccess.listDirectory(locked.path), .failed(EACCES)) }
    }

    func testTheLiveReadersCloseWhatTheyOpen() throws {
        let folder = try scratch()
        let file = folder.appendingPathComponent("file")
        try Data(sqlite).write(to: file)
        func lowestFreeDescriptor() -> Int32 {
            let fd = Darwin.open("/dev/null", O_RDONLY | O_CLOEXEC)
            Darwin.close(fd)
            return fd
        }
        let before = lowestFreeDescriptor()
        for _ in 0..<300 {
            _ = FullDiskAccess.readFile(file.path, 16)
            _ = FullDiskAccess.listDirectory(folder.path)
        }
        XCTAssertLessThan(lowestFreeDescriptor(), before + 50, "No descriptor or folder handle is left open")
    }

    func testLiveUsesTheRealReaders() throws {
        let source = try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/BatteryBar/Disk/DiskAccess.swift"), encoding: .utf8)
        let live = try XCTUnwrap(source.range(of: "static func live()")).lowerBound
        let body = String(source[live...].prefix(400))
        XCTAssertTrue(body.contains("readFile: readFile") && body.contains("listDirectory: listDirectory"),
                      "live() wires the real reader and lister:\n\(body)")
        for call in ["Darwin.open(", "Darwin.read(", "Darwin.close(", "opendir(", "readdir(", "closedir("] {
            XCTAssertTrue(source.contains(call), "The live readers use \(call)")
        }
    }
}

import Foundation
import Darwin

/// The places in Home where macOS asks the person before an app without
/// Full Disk Access reads them (1.1.1 T1, class A). An automatic refresh never
/// enters them without access, so no prompt ever appears in the background.
/// Mail, Messages, Safari and the like are refused silently and need no skip.
enum ProtectedPlaces {
    /// Relative to Home, in the order records list them.
    static let paths = ["Desktop", "Documents", "Downloads", "Library/CloudStorage", "Library/Containers",
                        "Library/Group Containers", "Library/Mobile Documents"]

    /// The full paths to skip in a scan of `home` (its real path).
    static func skipped(under home: String) -> Set<String> {
        Set(paths.map { home + "/" + $0 })
    }
}

/// Whether Haris has Full Disk Access, found without asking: read-only reads of
/// files and folders only Full Disk Access may read. They are refused silently,
/// never with a prompt, and none lies in a place that could ask (ProtectedPlaces).
enum FullDiskAccess {
    /// A file probe: the bytes read (at most the number asked), or the errno of
    /// the open or the read that failed.
    enum FileRead: Equatable { case read([UInt8]); case failed(Int32) }
    /// A folder probe: one entry was listed, or the errno of the refusal.
    enum Listing: Equatable { case listed; case failed(Int32) }

    struct Probe: Equatable {
        enum Kind: Equatable {
            /// Opened and its first `bytes` read, starting with `header`.
            case file(bytes: Int, header: [UInt8])
            /// Opened and one entry listed.
            case folder
        }
        let path: String
        let kind: Kind
    }

    static let sqliteHeader = Array("SQLite format 3\0".utf8)

    /// Cheapest first. macOS 27 refuses the person's own TCC.db and keeps
    /// CloudTabs.db only with iCloud tabs, so those two come last.
    static func probes(home: String) -> [Probe] {
        [Probe(path: "/Library/Application Support/com.apple.TCC/TCC.db", kind: .file(bytes: 16, header: sqliteHeader)),
         Probe(path: "/Library/Preferences/com.apple.TimeMachine.plist", kind: .file(bytes: 1, header: [])),
         Probe(path: home + "/Library/Safari", kind: .folder),
         Probe(path: home + "/Library/Mail", kind: .folder),
         Probe(path: home + "/Library/Application Support/com.apple.TCC/TCC.db", kind: .file(bytes: 0, header: [])),
         Probe(path: home + "/Library/Safari/CloudTabs.db", kind: .file(bytes: 0, header: []))]
    }

    /// Granted when any probe succeeds. A refusal or a missing path never
    /// counts and never stops the next probe; nothing proved means not granted.
    static func granted(home: String, readFile: (String, Int) -> FileRead, listDirectory: (String) -> Listing) -> Bool {
        probes(home: home).contains { probe in
            switch probe.kind {
            case let .file(count, header):
                guard case .read(let bytes) = readFile(probe.path, count) else { return false }
                return bytes.count >= count && bytes.starts(with: header)
            case .folder:
                return listDirectory(probe.path) == .listed
            }
        }
    }

    static func live() -> Bool {
        granted(home: FileManager.default.homeDirectoryForCurrentUser.path, readFile: readFile, listDirectory: listDirectory)
    }

    /// Opens `path` read-only, reads up to `count` bytes and closes it.
    static func readFile(_ path: String, _ count: Int) -> FileRead {
        let fd = Darwin.open(path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { return .failed(errno) }
        defer { Darwin.close(fd) }
        var bytes = [UInt8](repeating: 0, count: count)
        var filled = 0
        while filled < count {
            let got = bytes.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress! + filled, count - filled) }
            if got < 0 {
                if errno == EINTR { continue }
                return .failed(errno)
            }
            if got == 0 { break }
            filled += got
        }
        return .read(Array(bytes.prefix(filled)))
    }

    /// Opens the folder at `path`, lists one entry and closes it.
    static func listDirectory(_ path: String) -> Listing {
        guard let dir = opendir(path) else { return .failed(errno) }
        defer { closedir(dir) }
        errno = 0
        guard readdir(dir) != nil else { return .failed(errno == 0 ? ENOENT : errno) }
        return .listed
    }
}

import Foundation

/// A macOS process with a plain name (B7, Issue #460).
public struct KnownProcessEntry: Equatable {
    public let id: String
    public let displayName: String
    public let kind: ProcessKind
    /// Executable file names matched exactly.
    public let exactNames: [String]
    /// Executable file names matched by their start.
    public let prefixes: [String]

    init(_ id: String, _ displayName: String, kind: ProcessKind = .system, exact: [String] = [], prefixes: [String] = []) {
        self.id = id
        self.displayName = displayName
        self.kind = kind
        self.exactNames = exact
        self.prefixes = prefixes
    }
}

/// Plain names for common macOS processes that run outside any app. Short on purpose:
/// anything not here keeps its own name, with a "System" mark when it lives in a system folder.
public enum KnownProcesses {
    public static let entries: [KnownProcessEntry] = [
        KnownProcessEntry("window-server", "Screen display", exact: ["WindowServer"]),
        KnownProcessEntry("kernel", "macOS kernel", exact: ["kernel_task"]),
        KnownProcessEntry("spotlight", "Spotlight", exact: ["mds", "mds_stores", "mdbulkimport", "corespotlightd"], prefixes: ["mdworker"]),
        KnownProcessEntry("web-pages", "Web pages", kind: .webContent, prefixes: ["com.apple.WebKit."]),
        KnownProcessEntry("audio", "Audio", exact: ["coreaudiod"]),
        KnownProcessEntry("bluetooth", "Bluetooth", exact: ["bluetoothd"]),
        KnownProcessEntry("wifi", "Wi-Fi", exact: ["airportd", "wifid"]),
        KnownProcessEntry("photos-analysis", "Photos analysis", exact: ["photoanalysisd", "photolibraryd"]),
        KnownProcessEntry("time-machine", "Time Machine", exact: ["backupd", "backupd-helper"]),
        KnownProcessEntry("software-update", "Software Update", exact: ["softwareupdated", "softwareupdate_download_service"]),
        KnownProcessEntry("icloud", "iCloud", exact: ["cloudd", "bird"]),
        // Dropbox, Google Drive and OneDrive sync through it too, so it is not "iCloud".
        KnownProcessEntry("file-sync", "Cloud file sync", exact: ["fileproviderd"]),
        KnownProcessEntry("security", "Security checks", exact: ["syspolicyd", "trustd", "securityd", "XProtectService", "XprotectService"]),
        KnownProcessEntry("push", "Push notifications", exact: ["apsd"]),
        KnownProcessEntry("background-downloads", "Background downloads", exact: ["nsurlsessiond"]),
        KnownProcessEntry("launch-services", "App launching", exact: ["launchservicesd"]),
        KnownProcessEntry("logging", "System logging", exact: ["logd", "syslogd"]),
        KnownProcessEntry("disk-events", "Disk events", exact: ["fseventsd", "diskarbitrationd"]),
        KnownProcessEntry("power", "Power management", exact: ["powerd"]),
        KnownProcessEntry("siri", "Siri", exact: ["corespeechd", "assistantd", "siriknowledged"]),
        KnownProcessEntry("system-services", "System services", exact: ["launchd", "distnoted", "cfprefsd", "notifyd"]),
        KnownProcessEntry("system-monitoring", "System monitoring", exact: ["sysmond", "symptomsd", "runningboardd"]),
        KnownProcessEntry("media-analysis", "Media analysis", exact: ["mediaanalysisd"]),
        KnownProcessEntry("icloud-photos", "iCloud Photos", exact: ["cloudphotod"]),
        KnownProcessEntry("suggestions", "Suggestions", exact: ["suggestd", "knowledge-agent"]),
        KnownProcessEntry("graphics-compiler", "Graphics compiler", exact: ["MTLCompilerService"]),
        KnownProcessEntry("diagnostics", "Diagnostics", exact: ["ReportCrash", "spindump", "tailspind"]),
    ]

    private static let byExactName: [String: KnownProcessEntry] = Dictionary(
        entries.flatMap { entry in entry.exactNames.map { ($0, entry) } }, uniquingKeysWith: { first, _ in first })

    /// The entry matching an executable file name, exact names first; nil otherwise.
    public static func entry(forExecutableName name: String) -> KnownProcessEntry? {
        guard !name.isEmpty else { return nil }
        if let entry = byExactName[name] { return entry }
        return entries.first { $0.prefixes.contains(where: name.hasPrefix) }
    }
}

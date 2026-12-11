import AppKit

/// Sales task 7: where a Haris user writes for help. Contact Support… in the menus and
/// the Settings Help card open a new message in the user's mail app; nothing is sent
/// until they press Send, and it carries no personal data.
enum SupportMail {
    static let address = "support@bysamra.com"

    /// To support, subject "Haris support" (or `subject`), and below room to write, the two versions.
    /// Lines end in CRLF, as mailto (RFC 6068) asks.
    static func url(appVersion: String?, system: OperatingSystemVersion, subject: String = "Haris support") -> URL {
        var macOS = "\(system.majorVersion).\(system.minorVersion)"
        if system.patchVersion > 0 { macOS += ".\(system.patchVersion)" }
        var mail = URLComponents()
        mail.scheme = "mailto"
        mail.path = address
        mail.queryItems = [URLQueryItem(name: "subject", value: subject),
                           URLQueryItem(name: "body", value: "\r\n\r\n\r\n--\r\n" + (appVersion.map { "Haris \($0)" } ?? "Haris") + "\r\nmacOS \(macOS)")]
        return mail.url!
    }

    static func open() { open(using: { NSWorkspace.shared.open($0) }) }
    /// A suggestion for Haris, from the Extensions page.
    static func suggest() { suggest(using: { NSWorkspace.shared.open($0) }) }
    static func suggest(using opener: (URL) -> Void) {
        opener(url(appVersion: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String,
                   system: ProcessInfo.processInfo.operatingSystemVersion, subject: "Haris suggestion"))
    }
    static func open(using opener: (URL) -> Void) {
        opener(url(appVersion: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String,
                   system: ProcessInfo.processInfo.operatingSystemVersion))
    }
}

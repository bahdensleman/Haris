import AppKit

/// Issue #385: How to Uninstall… in the Settings Help card opens the uninstall guide on
/// the Haris site in the user's browser. The address carries nothing about this Mac or
/// this copy of Haris.
enum UninstallGuide {
    static let url = URL(string: "https://haris.bysamra.com/uninstall/")!

    static func open() { open(using: { NSWorkspace.shared.open($0) }) }
    static func open(using opener: (URL) -> Void) { opener(url) }
}

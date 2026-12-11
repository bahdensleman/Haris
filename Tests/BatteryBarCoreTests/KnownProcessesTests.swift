import XCTest
@testable import BatteryBarCore

final class KnownProcessesTests: XCTestCase {
    func testTheTableIsSmallAndConsistent() {
        let entries = KnownProcesses.entries
        XCTAssertTrue((20...40).contains(entries.count), "about thirty plain names, not a guess at every process")
        XCTAssertEqual(Set(entries.map(\.id)).count, entries.count, "ids are unique")
        let exact = entries.flatMap(\.exactNames)
        XCTAssertEqual(Set(exact).count, exact.count, "no two entries claim the same name")
        for entry in entries {
            XCTAssertFalse(entry.displayName.isEmpty)
            XCTAssertLessThanOrEqual(entry.displayName.count, 40)
            XCTAssertNil(entry.displayName.rangeOfCharacter(from: .decimalDigits), entry.displayName)
            XCTAssertTrue(entry.id.allSatisfy { ("a"..."z").contains($0) || $0 == "-" }, entry.id)
            XCTAssertTrue([.system, .webContent].contains(entry.kind), entry.id)
            XCTAssertFalse(entry.exactNames.isEmpty && entry.prefixes.isEmpty, entry.id)
            XCTAssertFalse(entry.prefixes.contains(""), entry.id)
        }
    }

    func testCommonMacOSProcessesGetPlainNames() {
        XCTAssertEqual(KnownProcesses.entry(forExecutableName: "WindowServer")?.displayName, "Screen display")
        XCTAssertEqual(KnownProcesses.entry(forExecutableName: "WindowServer")?.kind, .system)
        XCTAssertEqual(KnownProcesses.entry(forExecutableName: "kernel_task")?.displayName, "macOS kernel")
        let spotlight = ["mds", "mds_stores", "mdworker_shared", "corespotlightd"].map { KnownProcesses.entry(forExecutableName: $0)?.id }
        XCTAssertEqual(spotlight, Array(repeating: "spotlight", count: 4))
        XCTAssertEqual(KnownProcesses.entry(forExecutableName: "spotlight")?.displayName, nil)
        XCTAssertEqual(KnownProcesses.entry(forExecutableName: "fileproviderd")?.displayName, "Cloud file sync", "other sync apps use it too")
        XCTAssertEqual(KnownProcesses.entry(forExecutableName: "launchd")?.id, "system-services")
    }

    func testWebKitProcessesAreWebPages() {
        for name in ["com.apple.WebKit.WebContent", "com.apple.WebKit.WebContent.EnhancedSecurity", "com.apple.WebKit.Networking", "com.apple.WebKit.GPU"] {
            let entry = KnownProcesses.entry(forExecutableName: name)
            XCTAssertEqual(entry?.displayName, "Web pages", name)
            XCTAssertEqual(entry?.kind, .webContent, name)
        }
    }

    func testOtherNamesAreLeftAlone() {
        XCTAssertNil(KnownProcesses.entry(forExecutableName: "SWBBuildService"))
        XCTAssertNil(KnownProcesses.entry(forExecutableName: "Haris"))
        XCTAssertNil(KnownProcesses.entry(forExecutableName: "windowserver"), "an exact name matches exactly")
        XCTAssertNil(KnownProcesses.entry(forExecutableName: ""))
    }
}

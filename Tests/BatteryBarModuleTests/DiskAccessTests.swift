import XCTest
import Darwin
import DiskScanCore
@testable import BatteryBar

/// 1.1.1 T1: Full Disk Access is found without asking, and the protected places
/// are named once. The probe only ever sees an injected opener: nothing here
/// opens the owner's files or touches their privacy settings.
final class DiskAccessTests: XCTestCase {
    private let tcc = "/Home/Library/Application Support/com.apple.TCC/TCC.db"
    private let safari = "/Home/Library/Safari/CloudTabs.db"
    /// Issue #391: the newer probes come first; here they are all missing.
    private let newer = ["/Library/Application Support/com.apple.TCC/TCC.db", "/Library/Preferences/com.apple.TimeMachine.plist",
                         "/Home/Library/Safari", "/Home/Library/Mail"]

    /// `answers` are the errno of an open of the two older probes (0: opened).
    private func probe(_ answers: [String: Int32]) -> (granted: Bool, opened: [String]) {
        var opened: [String] = []
        let granted = FullDiskAccess.granted(home: "/Home", readFile: { path, _ in
            opened.append(path)
            let answer = answers[path] ?? ENOENT
            return answer == 0 ? .read([]) : .failed(answer)
        }, listDirectory: { path in
            opened.append(path)
            return .failed(ENOENT)
        })
        return (granted, opened)
    }

    func testAProbeThatOpensMeansAccess() {
        XCTAssertEqual(probe([tcc: 0]).granted, true)
        XCTAssertEqual(probe([tcc: 0]).opened, newer + [tcc], "The first older probe that opens decides")
    }

    func testARefusedProbeMeansNoAccess() {
        XCTAssertEqual(probe([tcc: EPERM]).granted, false)
        XCTAssertEqual(probe([tcc: EACCES]).granted, false)
        XCTAssertEqual(probe([tcc: EPERM, safari: EPERM]).opened, newer + [tcc, safari])
    }

    func testARefusalOfOneProbeStillTriesTheNext() {
        // Reported on macOS 27: TCC.db refused even with access granted.
        XCTAssertEqual(probe([tcc: EPERM, safari: 0]).granted, true)
        XCTAssertEqual(probe([tcc: EACCES, safari: 0]).opened, newer + [tcc, safari])
    }

    func testAMissingProbeFallsBackToTheNext() {
        XCTAssertEqual(probe([safari: 0]).granted, true)
        XCTAssertEqual(probe([safari: 0]).opened, newer + [tcc, safari])
        XCTAssertEqual(probe([safari: EPERM]).granted, false)
    }

    func testNoProbeAtAllMeansNoAccess() {
        XCTAssertFalse(probe([:]).granted, "Nothing to prove access: treated as missing, so nothing prompts")
        XCTAssertFalse(probe([tcc: EIO, safari: ENOENT]).granted)
    }

    func testASkipIgnoresCaseOnlyOnADiskThatDoes() {
        let exact = DiskScope(root: "/Home", devices: [1], skipped: ["/Home/Documents"])
        XCTAssertTrue(exact.skips("/Home/Documents"))
        XCTAssertFalse(exact.skips("/Home/documents"), "Another folder on a disk that minds case")
        let folded = DiskScope(root: "/Home", devices: [1], skipped: ["/Home/Documents"], ignoresCase: true)
        XCTAssertTrue(folded.skips("/Home/documents"))
        XCTAssertFalse(folded.skips("/Home/Documents2"))
    }

    func testTheProtectedPlacesAreTheOnesThatPrompt() {
        XCTAssertEqual(ProtectedPlaces.paths, ["Desktop", "Documents", "Downloads", "Library/CloudStorage", "Library/Containers",
                                               "Library/Group Containers", "Library/Mobile Documents"])
        XCTAssertEqual(ProtectedPlaces.skipped(under: "/Users/me"), Set(ProtectedPlaces.paths.map { "/Users/me/" + $0 }))
    }
}

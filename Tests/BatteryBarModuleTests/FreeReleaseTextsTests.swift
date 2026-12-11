import CryptoKit
import XCTest

/// Issue #580 (owner decision D-057, step 3): the texts that ship with Haris describe a
/// free Haris. Issue #584 (step 4): Haris is free software under the GPL-3.0, so the notes
/// in the DMG and the About panel say so and no longer forbid copying or changing it.
/// Reads only files in this repository. The support replies are private docs; their
/// checks are in PrivateRepoTests.swift, which the public copy leaves out.
final class FreeReleaseTextsTests: XCTestCase {
    private let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    /// The file with every run of white space made one space, so a phrase may wrap.
    private func flat(_ path: String) throws -> String {
        try String(contentsOf: repo.appendingPathComponent(path), encoding: .utf8)
            .split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    // MARK: - The license and privacy notes (EULA.txt, shown in the DMG and on the site)

    func testTheNotesSayHarisIsFreeSoftwareUnderTheGPL() throws {
        let notes = try flat("EULA.txt")
        XCTAssertTrue(notes.hasPrefix("HARIS LICENSE AND PRIVACY NOTES"), String(notes.prefix(60)))
        for phrase in ["Haris is free software, made by Bahden.", "use, study, share and change it",
                       "GNU General Public License, version 3 (GPL-3.0)", "https://www.gnu.org/licenses/gpl-3.0.html",
                       "The source code is at https://github.com/bahdensleman/Haris.", "NO WARRANTY",
                       "sections 15 and 16 of the GPL-3.0", "no account or license key", "contacts no license server",
                       "Copyright (C) 2026 Bahden"] {
            XCTAssertTrue(notes.contains(phrase), "the notes should say: \(phrase)")
        }
    }

    func testTheNotesNoLongerForbidCopyingOrChangingHaris() throws {
        let notes = try flat("EULA.txt")
        for gone in ["END USER LICENSE AGREEMENT", "WHAT YOU MAY NOT DO", "may not", "decompile", "reverse engineer",
                     "non-transferable", "TERMINATION", "All rights reserved", "licensed, not sold",
                     "Haris Pro", "Polar", "refund", "trial", "purchase"] {
            XCTAssertNil(notes.range(of: gone, options: .caseInsensitive), "the notes should no longer say: \(gone)")
        }
    }

    func testTheNotesSayWhatTheNewSpeedTestsDo() throws {
        let notes = try flat("EULA.txt")
        for phrase in ["Network Speed", "Apple's network test", "Apple's servers", "only when you start it",
                       "Disk Speed", "temporary test files", "tries to remove them when the test ends",
                       "If it can't confirm they're gone, it tells you where to look"] {
            XCTAssertTrue(notes.contains(phrase), "the notes should say: \(phrase)")
        }
    }

    /// Codex r1 on PR #585: every paragraph is pinned, not only the phrases above. The owner
    /// approved this exact text on 2026-12-10 (#584); a change needs a new approval and a new hash.
    func testTheNotesAreTheOwnerApprovedText() throws {
        let data = try Data(contentsOf: repo.appendingPathComponent("EULA.txt"))
        let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(hash, "18caa478ae3274506b3f36cd9050e9bda0cb29744e10a8749624d3540e978d5e")
    }

    // MARK: - About Haris

    func testAboutSaysHarisIsFreeSoftware() throws {
        let build = try String(contentsOf: repo.appendingPathComponent("build.sh"), encoding: .utf8)
        XCTAssertTrue(build.contains("<key>NSHumanReadableCopyright</key><string>© 2026 Bahden. Free software under the GPL-3.0.</string>"),
                      "About Haris shows the GPL line")
        XCTAssertFalse(build.contains("All rights reserved"), "About Haris no longer says All rights reserved")
    }
}

import XCTest
@testable import BatteryBarCore

/// B10: what each alert's glow means and how the settings shape it. Pure values; nothing is shown.
final class ScreenGlowPolicyTests: XCTestCase {
    func testEachKindHasItsMeaningAndOnlyChargerConnectedHasNoNotification() {
        for kind in AlertKind.allCases {
            let expected: GlowMeaning = kind == .chargerConnected ? .good : kind == .chargerDisconnected ? .change : .attention
            XCTAssertEqual(kind.glowMeaning, expected, "\(kind)")
            XCTAssertEqual(kind.hasNotification, kind != .chargerConnected, "\(kind)")
        }
    }

    func testThePlanFollowsTheSettingsAndReduceMotion() {
        XCTAssertNil(GlowPolicy.plan(for: .heat, settings: GlowSettings(enabled: false), reduceMotion: false), "Turned off: no glow")
        XCTAssertEqual(GlowPolicy.plan(for: .chargerDisconnected, settings: GlowSettings(strength: .bold, everyDisplay: false), reduceMotion: false),
                       GlowPlan(meaning: .change, strength: .bold, animated: true, everyDisplay: false))
        XCTAssertEqual(GlowPolicy.plan(for: .chargerConnected, settings: GlowSettings(), reduceMotion: true),
                       GlowPlan(meaning: .good, strength: .medium, animated: false, everyDisplay: true), "Reduce Motion: shown still")
        XCTAssertEqual(GlowPolicy.plan(for: .lowBattery, settings: GlowSettings(strength: .subtle), reduceMotion: false),
                       GlowPlan(meaning: .attention, strength: .subtle, animated: true, everyDisplay: true))
    }

    func testBoldLastsLonger() {
        func duration(_ strength: GlowStrength) -> Double {
            GlowPlan(meaning: .attention, strength: strength, animated: true, everyDisplay: true).duration
        }
        XCTAssertEqual(duration(.subtle), 2.5)
        XCTAssertEqual(duration(.medium), 2.5)
        XCTAssertEqual(duration(.bold), 3.0)
    }
}

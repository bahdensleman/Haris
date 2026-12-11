import Foundation

/// B10: how strongly the screen edges glow.
public enum GlowStrength: String, Codable, CaseIterable { case subtle, medium, bold }

/// B10: saved with the alert settings. On by default, Medium, on every display. An
/// unknown strength makes the whole saved settings unreadable, as any invalid value does.
public struct GlowSettings: Codable, Equatable {
    public var enabled: Bool
    public var strength: GlowStrength
    /// Off: only the display with the mouse pointer glows.
    public var everyDisplay: Bool
    public init(enabled: Bool = true, strength: GlowStrength = .medium, everyDisplay: Bool = true) {
        self.enabled = enabled; self.strength = strength; self.everyDisplay = everyDisplay
    }
}

/// What a glow says: red for attention, amber for a change, green for good news.
public enum GlowMeaning: Equatable { case attention, change, good }

extension AlertKind {
    public var glowMeaning: GlowMeaning {
        switch self {
        case .chargerConnected: return .good
        case .chargerDisconnected: return .change
        case .heat, .diskSpace, .lowBattery, .busyApp, .driveHealth, .memoryPressure, .batteryWarm: return .attention
        }
    }
    /// Only the glow-only Charger Connected has no notification.
    public var hasNotification: Bool { self != .chargerConnected }
}

/// One glow, decided before anything is drawn.
public struct GlowPlan: Equatable {
    public let meaning: GlowMeaning
    public let strength: GlowStrength
    /// False under Reduce Motion: it appears still, fades out once and never pulses.
    public let animated: Bool
    public let everyDisplay: Bool
    public init(meaning: GlowMeaning, strength: GlowStrength, animated: Bool, everyDisplay: Bool) {
        self.meaning = meaning; self.strength = strength; self.animated = animated; self.everyDisplay = everyDisplay
    }
    /// Seconds from the first frame to the last; Bold holds a little longer.
    public var duration: Double { strength == .bold ? 3.0 : 2.5 }
}

public enum GlowPolicy {
    /// The glow for an alert that fired, or nil when the glow is turned off. A muted
    /// rule hands out no alert, so it never reaches here; whether the displays are
    /// asleep is the app's live state, not policy.
    public static func plan(for kind: AlertKind, settings: GlowSettings, reduceMotion: Bool) -> GlowPlan? {
        guard settings.enabled else { return nil }
        return GlowPlan(meaning: kind.glowMeaning, strength: settings.strength, animated: !reduceMotion,
                        everyDisplay: settings.everyDisplay)
    }
}

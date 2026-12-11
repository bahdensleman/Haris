import XCTest
import AppKit
import BatteryBarCore
@testable import BatteryBar

/// B10 step 2: the glow windows, built for synthetic displays on a recorded clock.
/// No window is ordered onto the owner's displays and nothing reads the real ones.
final class ScreenGlowWindowTests: XCTestCase {
    /// A real glow window that never comes to the front.
    final class QuietWindow: ScreenGlowWindow {
        var fronted = 0
        var closed = 0
        override func orderFrontRegardless() { fronted += 1 }
        override func close() { closed += 1; super.close() }
    }
    final class Scheduled {
        let delay: Double
        let run: () -> Void
        var cancelled = false
        init(_ delay: Double, _ run: @escaping () -> Void) { self.delay = delay; self.run = run }
    }
    private final class Fixture {
        var displays = [GlowDisplay(id: 1, frame: CGRect(x: 0, y: 0, width: 1440, height: 900)),
                        GlowDisplay(id: 2, frame: CGRect(x: 1440, y: 0, width: 1920, height: 1080))]
        var pointer: UInt32? = 2
        var main: UInt32? = 1
        var scheduled: [Scheduled] = []
        var made: [QuietWindow] = []
        let center = NotificationCenter()
        lazy var presenter = ScreenGlowPresenter(
            displays: { [unowned self] in self.displays }, pointerDisplay: { [unowned self] in self.pointer },
            mainDisplay: { [unowned self] in self.main },
            schedule: { [unowned self] delay, run in
                let task = Scheduled(delay, run)
                self.scheduled.append(task)
                return { task.cancelled = true }
            },
            workspace: center, application: center,
            makeWindow: { [unowned self] display in
                let window = QuietWindow(display: display)
                self.made.append(window)
                return window
            })
        var open: [QuietWindow] { made.filter { $0.closed == 0 } }
        func post(_ name: Notification.Name) { center.post(name: name, object: nil) }
    }
    static func plan(_ meaning: GlowMeaning = .attention, _ strength: GlowStrength = .medium,
                     animated: Bool = true, everyDisplay: Bool = true) -> GlowPlan {
        GlowPlan(meaning: meaning, strength: strength, animated: animated, everyDisplay: everyDisplay)
    }

    func testAGlowWindowNeverTakesTheMouseTheFocusOrASpace() {
        let display = GlowDisplay(id: 7, frame: CGRect(x: 100, y: 50, width: 1280, height: 800))
        let window = ScreenGlowWindow(display: display)
        defer { window.close() }
        XCTAssertEqual(window.styleMask, .borderless)
        XCTAssertTrue(window.ignoresMouseEvents)
        XCTAssertFalse(window.hasShadow)
        XCTAssertFalse(window.isOpaque)
        XCTAssertEqual(window.backgroundColor, .clear)
        XCTAssertEqual(window.level, .screenSaver)
        for behavior: NSWindow.CollectionBehavior in [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle] {
            XCTAssertTrue(window.collectionBehavior.contains(behavior), "\(behavior)")
        }
        XCTAssertFalse(window.canBecomeKey)
        XCTAssertFalse(window.canBecomeMain)
        XCTAssertFalse(window.isReleasedWhenClosed)
        XCTAssertEqual(window.frame, display.frame, "The whole display, menu bar included")
    }

    func testEveryDisplayGlowsOrOnlyThePointersDisplay() {
        let f = Fixture()
        XCTAssertTrue(f.presenter.show(Self.plan(everyDisplay: true)))
        XCTAssertEqual(Set(f.presenter.live.keys), [1, 2])
        XCTAssertEqual(f.presenter.live[2]?.frame, f.displays[1].frame)
        XCTAssertEqual(f.made.map(\.fronted), [1, 1], "Each window comes to the front once, without activating Haris")
        f.presenter.hideAll()

        XCTAssertTrue(f.presenter.show(Self.plan(everyDisplay: false)))
        XCTAssertEqual(Set(f.presenter.live.keys), [2], "Only the display with the pointer")
        f.presenter.hideAll()

        f.pointer = nil
        XCTAssertTrue(f.presenter.show(Self.plan(everyDisplay: false)))
        XCTAssertEqual(Set(f.presenter.live.keys), [1], "No pointer display: the main display")
        f.presenter.hideAll()
    }

    func testASecondGlowReplacesTheFirst() throws {
        let f = Fixture()
        f.presenter.show(Self.plan(.attention))
        f.presenter.show(Self.plan(.good))
        XCTAssertEqual(f.presenter.live.count, 2)
        XCTAssertEqual(f.open.count, 2, "Never two windows on one display")
        XCTAssertEqual(f.presenter.live.values.map { $0.plan?.meaning }, [.good, .good], "The new colour")
        XCTAssertEqual(f.scheduled.count, 2)
        XCTAssertTrue(try XCTUnwrap(f.scheduled.first).cancelled, "The first glow's end no longer runs")
        XCTAssertFalse(try XCTUnwrap(f.scheduled.last).cancelled)
        f.presenter.hideAll()
    }

    func testTheGlowIsGoneAfterItsDuration() throws {
        let f = Fixture()
        f.presenter.show(Self.plan(.change, .medium))
        let end = try XCTUnwrap(f.scheduled.last)
        XCTAssertEqual(end.delay, 2.5)
        end.run()
        XCTAssertTrue(f.presenter.live.isEmpty)
        XCTAssertEqual(f.made.count, 2)
        XCTAssertEqual(f.open.count, 0, "Every window is closed")

        f.presenter.show(Self.plan(.attention, .bold))
        XCTAssertEqual(f.scheduled.last?.delay, 3.0, "Bold holds a little longer")
        f.presenter.hideAll()
    }

    func testNothingGlowsWhileTheDisplaysSleepOrTheSessionIsAway() {
        let f = Fixture()
        _ = f.presenter
        let pairs: [(away: Notification.Name, back: Notification.Name)] = [
            (NSWorkspace.screensDidSleepNotification, NSWorkspace.screensDidWakeNotification),
            (NSWorkspace.sessionDidResignActiveNotification, NSWorkspace.sessionDidBecomeActiveNotification)]
        for (away, back) in pairs {
            f.post(away)
            XCTAssertTrue(f.presenter.screensAsleep || f.presenter.sessionInactive, "\(away.rawValue)")
            XCTAssertFalse(f.presenter.show(Self.plan()), "\(away.rawValue)")
            XCTAssertEqual(f.made.count, 0, "No window is made: \(away.rawValue)")
            f.post(back)
            XCTAssertFalse(f.presenter.screensAsleep || f.presenter.sessionInactive, "\(back.rawValue)")
        }
        XCTAssertTrue(f.presenter.show(Self.plan()), "Awake again: it glows")
        XCTAssertEqual(f.presenter.live.count, 2)
        f.presenter.hideAll()
    }

    func testAGlowShowingIsTakenAwayWhenTheDisplaysSleepOrTheSessionGoesAway() {
        for away in [NSWorkspace.screensDidSleepNotification, NSWorkspace.sessionDidResignActiveNotification] {
            let f = Fixture()
            f.presenter.show(Self.plan())
            XCTAssertEqual(f.open.count, 2)
            f.post(away)
            XCTAssertTrue(f.presenter.live.isEmpty, "\(away.rawValue)")
            XCTAssertEqual(f.open.count, 0, "\(away.rawValue)")
            XCTAssertTrue(f.scheduled.last?.cancelled ?? false, "\(away.rawValue)")
        }
    }

    func testADisplayThatGoesAwayLosesItsWindow() throws {
        let f = Fixture()
        f.presenter.show(Self.plan())
        let second = try XCTUnwrap(f.presenter.live[2] as? QuietWindow)
        let width = try XCTUnwrap(f.presenter.live[1]?.edgeWidth)
        f.displays = [GlowDisplay(id: 1, frame: CGRect(x: 0, y: 0, width: 1512, height: 982))]
        f.post(NSApplication.didChangeScreenParametersNotification)
        XCTAssertEqual(Set(f.presenter.live.keys), [1])
        XCTAssertEqual(second.closed, 1)
        XCTAssertEqual(f.presenter.live[1]?.frame, f.displays[0].frame, "A display that changed size is covered again")
        XCTAssertGreaterThan(f.presenter.live[1]?.edgeWidth ?? 0, width, "Its edges follow the bigger display")
        f.presenter.hideAll()
    }

    func testHideAllClosesEverything() throws {
        let f = Fixture()
        f.presenter.show(Self.plan())
        f.presenter.hideAll()
        XCTAssertTrue(f.presenter.live.isEmpty)
        XCTAssertEqual(f.made.count, 2)
        XCTAssertEqual(f.open.count, 0)
        XCTAssertTrue(try XCTUnwrap(f.scheduled.first).cancelled)
    }

    func testReduceMotionShowsAStillGlowThatFadesOnce() throws {
        let display = GlowDisplay(id: 1, frame: CGRect(x: 0, y: 0, width: 1440, height: 900))
        let still = ScreenGlowWindow(display: display)
        defer { still.close() }
        still.run(Self.plan(.attention, .bold, animated: false))
        let stillLayer = try XCTUnwrap(still.glowLayer)
        XCTAssertEqual(stillLayer.opacity, 1, "At full strength at once")
        XCTAssertEqual(stillLayer.animationKeys() ?? [], ["fade"], "No entrance and no pulse: one fade out")

        let moving = ScreenGlowWindow(display: display)
        defer { moving.close() }
        moving.run(Self.plan(.attention, .bold, animated: true))
        let movingLayer = try XCTUnwrap(moving.glowLayer)
        XCTAssertEqual(movingLayer.animationKeys() ?? [], ["glow"])
        let glow = try XCTUnwrap(movingLayer.animation(forKey: "glow") as? CAKeyframeAnimation)
        let values = try XCTUnwrap(glow.values as? [Double])
        XCTAssertEqual(values.first, 0, "It fades in")
        XCTAssertEqual(values.last, 0, "It fades out")
        XCTAssertTrue(values.contains { $0 > 0 && $0 < 1 }, "Bold pulses once")
        XCTAssertEqual(glow.duration, 3.0)

        let medium = ScreenGlowWindow(display: display)
        defer { medium.close() }
        medium.run(Self.plan(.attention, .medium, animated: true))
        let mediumValues = try XCTUnwrap((medium.glowLayer?.animation(forKey: "glow") as? CAKeyframeAnimation)?.values as? [Double])
        XCTAssertFalse(mediumValues.contains { $0 > 0 && $0 < 1 }, "Only Bold pulses")
    }

    func testStrengthsDifferInWidthAndOpacityAndMeaningsInColour() {
        let display = GlowDisplay(id: 1, frame: CGRect(x: 0, y: 0, width: 1440, height: 900))
        let windows = GlowStrength.allCases.map { strength -> ScreenGlowWindow in
            let window = ScreenGlowWindow(display: display)
            window.run(Self.plan(.good, strength))
            return window
        }
        defer { windows.forEach { $0.close() } }
        let widths = windows.map(\.edgeWidth), opacities = windows.map(\.edgeOpacity)
        XCTAssertEqual(GlowStrength.allCases, [.subtle, .medium, .bold])
        XCTAssertGreaterThan(widths[0], 0)
        XCTAssertTrue(widths[0] < widths[1] && widths[1] < widths[2], "\(widths)")
        XCTAssertGreaterThan(opacities[0], 0)
        XCTAssertTrue(opacities[0] < opacities[1] && opacities[1] < opacities[2] && opacities[2] <= 1, "\(opacities)")
        for window in windows {
            XCTAssertEqual(window.edges.count, 4, "One gradient per edge")
            XCTAssertEqual(window.plan?.meaning, .good)
        }
        XCTAssertEqual(ScreenGlowWindow.color(for: .attention), .systemRed)
        XCTAssertEqual(ScreenGlowWindow.color(for: .change), .systemOrange)
        XCTAssertEqual(ScreenGlowWindow.color(for: .good), .systemGreen)
    }
}

import XCTest
@testable import BatteryBarCore

/// Recording effects exercise the production policy; they implement no policy decisions.
final class WindowLifecycleTests: XCTestCase {
    private final class Recorder {
        var events: [String] = []
        var rendering = false
        var cancelledBindings = 0
        var presented: [WindowTaskSnapshot] = []
        var stops: [String] = []
        var snapshot = WindowTaskSnapshot(taskID: "first", statusText: "Running", canStop: true)
        var lateCancellationRendering: [Bool] = []
        var effects: WindowLifecycleEffects {
            .init(configureAccessory: { self.events.append("accessory") },
                  createWindow: { self.events.append("create") },
                  showAndActivate: { self.events.append("show") },
                  hideWindow: { self.events.append("hide") },
                  setRendering: { self.rendering = $0; self.events.append("render:\($0)") },
                  beginPageBindings: {
                      self.events.append("bind")
                      return {
                          self.cancelledBindings += 1
                          self.lateCancellationRendering.append(self.rendering)
                          self.events.append("cancel-page")
                      }
                  }, taskSnapshot: { self.snapshot },
                  presentTask: { self.presented.append($0) },
                  requestStop: { self.stops.append($0) },
                  pauseRendering: { self.events.append("pause:\($0)") })
        }
    }
    func testLaunchReasonsConfigureAccessoryExactlyOnceAndExplicitOpenOverridesBackground() {
        for reason in [WindowLaunchReason.manual, .loginItem, .unknown] {
            let r = Recorder(); let subject = WindowLifecycle(effects: r.effects)
            subject.launch(reason); subject.launch(.manual)
            XCTAssertEqual(r.events.filter { $0 == "accessory" }.count, 1, "\(reason)")
            XCTAssertEqual(r.events.filter { $0 == "create" }.count, reason == .manual ? 1 : 0)
            XCTAssertEqual(r.events.filter { $0 == "show" }.count, reason == .manual ? 1 : 0)
            subject.open()
            XCTAssertEqual(r.events.filter { $0 == "create" }.count, 1)
            XCTAssertEqual(r.events.filter { $0 == "bind" }.count, 1)
            XCTAssertEqual(r.events.filter { $0 == "show" }.count, reason == .manual ? 2 : 1)
            XCTAssertEqual(r.presented.last, r.snapshot)
            XCTAssertEqual(r.stops, [])
        }
    }
    /// 1.1.1 T4a: an open window that can't be seen stops its readings, and only those.
    func testAHiddenOpenWindowPausesRenderingAndShowingItResumes() {
        let r = Recorder(); let subject = WindowLifecycle(effects: r.effects)
        subject.setOnScreen(false)
        subject.launch(.manual)
        r.events = []
        subject.setOnScreen(false); subject.setOnScreen(false)
        subject.setOnScreen(true); subject.setOnScreen(true)
        subject.setOnScreen(false)
        XCTAssertEqual(r.events, ["pause:true", "pause:false", "pause:true"], "Only changes count, and nothing else happens")
        XCTAssertEqual(r.cancelledBindings, 0, "Hiding keeps the page bindings; only closing ends them")
        subject.close()
        r.events = []
        subject.setOnScreen(true); subject.setOnScreen(false)
        XCTAssertEqual(r.events, [], "A closed window has nothing to pause")
        subject.open()
        XCTAssertEqual(r.events.filter { $0.hasPrefix("pause") }, [], "Opening starts on screen")
        subject.setOnScreen(true)
        XCTAssertEqual(r.events.filter { $0.hasPrefix("pause") }, [], "Already on screen")
        subject.setOnScreen(false)
        XCTAssertEqual(r.events.filter { $0.hasPrefix("pause") }, ["pause:true"])
        subject.shutdown()
        r.events = []
        subject.setOnScreen(true)
        XCTAssertEqual(r.events, [], "Silent after shutdown")
    }

    /// Codex r1 on PR #316: opening a hidden window resumes its readings before showing it.
    func testOpeningAPausedWindowResumesBeforeShowing() {
        let r = Recorder(); let subject = WindowLifecycle(effects: r.effects)
        subject.launch(.manual); subject.setOnScreen(false)
        r.events = []
        subject.open()
        XCTAssertEqual(r.events.filter { $0.hasPrefix("pause") || $0 == "show" }, ["pause:false", "show"])
        subject.setOnScreen(true)
        XCTAssertEqual(r.events.filter { $0.hasPrefix("pause") }, ["pause:false"], "Already resumed")
    }

    func testCloseRevokesRenderingBeforeCancellationAndReusesWindowWithFreshBindings() {
        let r = Recorder(); let subject = WindowLifecycle(effects: r.effects)
        subject.launch(.manual); subject.open(); subject.close(); subject.close()
        XCTAssertEqual(r.events, ["accessory", "create", "bind", "render:true", "show", "show", "render:false", "cancel-page", "hide"])
        XCTAssertEqual(r.cancelledBindings, 1)
        XCTAssertEqual(r.lateCancellationRendering, [false], "A cancellation-triggered late callback sees rendering revoked")
        XCTAssertFalse(r.rendering)
        let before = r.presented.count
        subject.refreshTask()
        XCTAssertEqual(r.presented.count, before, "Hidden task notification cannot draw")
        subject.open()
        XCTAssertEqual(r.events.filter { $0 == "create" }.count, 1)
        XCTAssertEqual(r.events.filter { $0 == "bind" }.count, 2)
        XCTAssertTrue(r.rendering)
        XCTAssertEqual(r.stops, [], "Closing and reopening must not request task cancellation")
    }
    func testTaskCompletedWhileHiddenIsPresentedFromExternalOwnerOnReopen() {
        let r = Recorder(); let subject = WindowLifecycle(effects: r.effects)
        subject.launch(.manual); subject.close()
        r.snapshot = .init(taskID: "first", statusText: "Completed: 8 results", canStop: false)
        subject.refreshTask(); subject.open(); subject.stopTask()
        XCTAssertEqual(r.presented.last, r.snapshot)
        XCTAssertEqual(r.presented.map(\.statusText), ["Running", "Completed: 8 results"])
        XCTAssertEqual(r.stops, [], "A completed task cannot be stopped or restarted by lifecycle")
    }
    func testStopRereadsCurrentTaskIDAndRunningStateRatherThanCachedPresentation() {
        let r = Recorder(); let subject = WindowLifecycle(effects: r.effects)
        subject.launch(.manual); subject.close()
        r.snapshot = .init(taskID: "second", statusText: "Second running", canStop: true)
        subject.open()
        XCTAssertEqual(r.presented.last, r.snapshot, "Reopen restores the running task and Stop state")
        r.snapshot = .init(taskID: "third", statusText: "Third running", canStop: true)
        subject.stopTask()
        r.snapshot = .init(taskID: nil, statusText: "Idle", canStop: true)
        subject.stopTask()
        r.snapshot = .init(taskID: "finished", statusText: "Completed", canStop: false)
        subject.stopTask()
        XCTAssertEqual(r.stops, ["third"], "Only a fresh current stoppable identity may be forwarded")
    }
    func testVisibleTaskUpdatesAreExternalAndShutdownIsIdempotentAndTerminal() {
        let r = Recorder(); let subject = WindowLifecycle(effects: r.effects)
        subject.launch(.manual)
        r.snapshot = .init(taskID: "first", statusText: "60%", canStop: true)
        subject.refreshTask()
        XCTAssertEqual(r.presented.map(\.statusText), ["Running", "60%"])
        subject.shutdown(); subject.shutdown()
        let events = r.events; let presentations = r.presented
        subject.open(); subject.launch(.manual); subject.refreshTask(); subject.stopTask()
        XCTAssertEqual(r.events, events)
        XCTAssertEqual(r.presented, presentations)
        XCTAssertEqual(r.cancelledBindings, 1)
        XCTAssertEqual(r.lateCancellationRendering, [false])
        XCTAssertEqual(r.stops, [])
    }
}

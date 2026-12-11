import XCTest
import BatteryBarPlatform

/// macOS's power signal also fires for charge and time changes; only a real
/// switch between charger and battery may ask for a battery read.
final class PowerSourceObserverTests: XCTestCase {
    func testOnlyARealSwitchBetweenChargerAndBatteryCounts() {
        var type: String? = "AC Power"
        var changes = 0
        let observer = PowerSourceObserver(currentType: { type }, onChange: { changes += 1 })
        observer.start(listening: false)
        observer.signalReceived()
        XCTAssertEqual(changes, 0, "A charge or time update on the same source is ignored")
        type = "Battery Power"; observer.signalReceived()
        XCTAssertEqual(changes, 1, "Unplugging counts")
        observer.signalReceived(); observer.signalReceived()
        XCTAssertEqual(changes, 1, "Repeated signals on battery are ignored")
        type = "AC Power"; observer.signalReceived()
        XCTAssertEqual(changes, 2, "Plugging in counts")
        type = nil; observer.signalReceived()
        XCTAssertEqual(changes, 2, "An unreadable source is not a switch")
        type = "AC Power"; observer.signalReceived()
        XCTAssertEqual(changes, 2, "Still the charger after a gap in readings")
    }
}
